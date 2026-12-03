/* xapian-module.cc --- a small, opinionated Xapian bridge for Emacs.
 *
 * Records are plists.  A database carries a field spec, stored in its
 * metadata, which says how each plist key is indexed and queried:
 *
 *   (:name "node" :prefix "XN" :index text :query content)
 *   (:name "type" :prefix "K"  :index exact :query filter)
 *
 * :index is exact | text | substring; :query is content | filter.
 * :key (default: :name) is the plist key; :stem stems the field and
 * pre-stems matching query terms; :slot puts the value in a value slot.
 *
 * Results stream to Lisp over a Unix domain socket.  Wire format per
 * record:
 *
 *     <score>\t<length>\n<length bytes of stored data>
 *
 * terminated by "END", or "ERROR\t<description>".
 *
 * Set XAPIAN_DEBUG in the environment for a stderr trace of the field
 * spec, the prepared and parsed query, and the match count.
 */

#include <emacs-module.h>
#include <xapian.h>

#include <algorithm>
#include <cctype>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <set>
#include <string>
#include <thread>
#include <vector>

#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

extern "C" {
int plugin_is_GPL_compatible = 1;
}

namespace {

bool debug_enabled() { return ::getenv("XAPIAN_DEBUG") != nullptr; }

/* ------------------------------------------------------------------ */
/* Emacs plumbing                                                      */
/* ------------------------------------------------------------------ */

emacs_value sym(emacs_env *env, const char *name) { return env->intern(env, name); }
emacs_value enil(emacs_env *env) { return sym(env, "nil"); }
emacs_value et(emacs_env *env)   { return sym(env, "t"); }

bool is_nil(emacs_env *env, emacs_value v) { return !env->is_not_nil(env, v); }

void signal_error(emacs_env *env, const std::string &msg)
{
  emacs_value s   = env->make_string(env, msg.c_str(), msg.size());
  emacs_value lst = env->funcall(env, sym(env, "list"), 1, &s);
  env->non_local_exit_signal(env, sym(env, "error"), lst);
}

emacs_value call1(emacs_env *env, const char *fn, emacs_value a)
{
  emacs_value f = sym(env, fn);
  return env->funcall(env, f, 1, &a);
}

bool lisp_eq(emacs_env *env, emacs_value a, emacs_value b)
{
  emacs_value args[2] = { a, b };
  return !is_nil(env, env->funcall(env, sym(env, "eq"), 2, args));
}

bool is_string(emacs_env *env, emacs_value v)
{
  return !is_nil(env, call1(env, "stringp", v));
}

bool is_symbol(emacs_env *env, emacs_value v)
{
  return !is_nil(env, call1(env, "symbolp", v));
}

std::string to_std_string(emacs_env *env, emacs_value v)
{
  ptrdiff_t len = 0;
  if (!env->copy_string_contents(env, v, nullptr, &len))
    return std::string();
  std::string out;
  if (len > 1) {
    out.resize(static_cast<size_t>(len - 1));
    env->copy_string_contents(env, v, &out[0], &len);
  }
  return out;
}

emacs_value mkstring(emacs_env *env, const std::string &s)
{
  return env->make_string(env, s.c_str(), s.size());
}

/* A Lisp string or symbol as a std::string; "" otherwise. */
std::string as_string(emacs_env *env, emacs_value v)
{
  if (is_nil(env, v))    return std::string();
  if (is_string(env, v)) return to_std_string(env, v);
  if (is_symbol(env, v)) return to_std_string(env, call1(env, "symbol-name", v));
  return std::string();
}

/* A value may be a string, a symbol, or a list of either.  One record
   can therefore carry many values for one field -- an info node's
   ancestors, say -- and each is indexed. */
std::vector<std::string> as_strings(emacs_env *env, emacs_value v)
{
  std::vector<std::string> out;
  if (is_nil(env, v))
    return out;
  if (is_string(env, v) || is_symbol(env, v)) {
    std::string s = as_string(env, v);
    if (!s.empty())
      out.push_back(s);
    return out;
  }
  emacs_value cur = v;
  while (!is_nil(env, cur)) {
    std::string s = as_string(env, call1(env, "car", cur));
    if (!s.empty())
      out.push_back(s);
    cur = call1(env, "cdr", cur);
  }
  return out;
}

/* Walk a plist looking for KEY.  Returns false if absent. */
bool plist_get(emacs_env *env, emacs_value plist, const char *key, emacs_value *out)
{
  emacs_value k   = sym(env, key);
  emacs_value cur = plist;
  while (!is_nil(env, cur)) {
    emacs_value head = call1(env, "car", cur);
    emacs_value tail = call1(env, "cdr", cur);
    if (lisp_eq(env, head, k)) {
      *out = call1(env, "car", tail);
      return true;
    }
    cur = call1(env, "cdr", tail);
  }
  return false;
}

/* ------------------------------------------------------------------ */
/* Field spec                                                          */
/* ------------------------------------------------------------------ */

enum class IndexMode { Exact, Text, Substring };
enum class QueryMode { Content, Filter };

struct Field {
  std::string key;      /* plist key          */
  std::string name;     /* query prefix name  */
  std::string prefix;   /* term prefix, "" = unprefixed */
  IndexMode   index = IndexMode::Text;
  QueryMode   query = QueryMode::Content;
  bool        stem  = false;
  int         slot  = -1;
};

/* Index every substring of length >= MIN of each alphanumeric run in S
   under prefix P, so P<frag> exists exactly when FRAG occurs anywhere
   inside a run.  `car' then reaches `car-safe', `setcar', `mapcar' and
   `cvs-car'.  Runs are lowercased, so matching is case-insensitive, and
   truncated at MAX_RUN so a pathological name cannot blow the index up
   quadratically. */
void index_substrings(Xapian::Document &doc, const std::string &s,
                      const std::string &prefix,
                      size_t min = 2, size_t max_len = 40, size_t max_run = 100)
{
  std::set<std::string> terms;
  std::string run;
  auto flush = [&]() {
    if (run.size() >= min) {
      if (run.size() > max_run)
        run.resize(max_run);
      for (size_t start = 0; start < run.size(); ++start)
        for (size_t len = min; len <= max_len && start + len <= run.size(); ++len)
          terms.insert(run.substr(start, len));
    }
    run.clear();
  };
  for (char c : s) {
    unsigned char u = static_cast<unsigned char>(c);
    if (std::isalnum(u))
      run += static_cast<char>(std::tolower(u));
    else
      flush();
  }
  flush();
  for (const std::string &t : terms)
    doc.add_term(prefix + t);
}

void index_value(Xapian::Document &doc, Xapian::TermGenerator &tg,
                 const Field &f, const std::string &s)
{
  switch (f.index) {
  case IndexMode::Exact:
    doc.add_term(f.prefix + s);
    break;
  case IndexMode::Substring:
    index_substrings(doc, s, f.prefix);
    break;
  case IndexMode::Text:
  default:
    /* STEM_SOME is what the query parser assumes: it stems terms with
       no prefix and leaves prefixed terms (identifiers) alone.  STEM_ALL
       here would store a different term than the parser searches for,
       so unprefixed text would stop matching. */
    tg.set_stemming_strategy(Xapian::TermGenerator::STEM_SOME);
    tg.index_text(s, 1, f.prefix);
    break;
  }
}

/* Rewrite "name:word" to "name:stem(word)" for fields with :stem, so a
   stemmed prefixed field matches inflections.  Xapian's parser will not
   do this itself: STEM_SOME skips prefixed terms and STEM_ALL would
   stem the fields that must stay exact.

   Note: with the index side also on STEM_SOME, a *prefixed* field is
   never stemmed at index time, so :stem only has an effect on the
   unprefixed field.  A prefixed field that needs stemming has to be
   pre-stemmed in C++ and indexed under the prefix with STEM_NONE. */
std::string prestem_query(const std::string &q, const std::vector<Field> &fields,
                          const Xapian::Stem &stem)
{
  std::string out;
  size_t i = 0, n = q.size();
  while (i < n) {
    bool hit = false;
    for (const Field &f : fields) {
      if (!f.stem || f.name.empty())
        continue;
      size_t fl = f.name.size();
      if (i + fl + 1 > n || q.compare(i, fl, f.name) != 0 || q[i + fl] != ':')
        continue;
      if (i > 0) {
        unsigned char p = static_cast<unsigned char>(q[i - 1]);
        if (std::isalnum(p) || p == '_' || p == '-')
          continue;
      }
      size_t j = i + fl + 1, start = j;
      while (j < n) {
        unsigned char c = static_cast<unsigned char>(q[j]);
        if (std::isalnum(c) || c == '_' || c == '-' || c == '\'')
          ++j;
        else
          break;
      }
      if (j == start)
        continue;
      std::string word = q.substr(start, j - start), s;
      try { s = stem(word); } catch (...) { s = word; }
      out += f.name;
      out += ':';
      out += s;
      i = j;
      hit = true;
      break;
    }
    if (!hit)
      out += q[i++];
  }
  return out;
}

/* ------------------------------------------------------------------ */
/* Database handle                                                     */
/* ------------------------------------------------------------------ */

struct Db {
  Xapian::WritableDatabase db;
  std::vector<Field>       fields;
  Xapian::Stem             stem;
  explicit Db(Xapian::WritableDatabase d)
    : db(std::move(d)), stem(Xapian::Stem("english")) {}
};

void db_finalizer(void *ptr) noexcept { delete static_cast<Db *>(ptr); }

Db *get_db(emacs_env *env, emacs_value v)
{
  if (is_nil(env, v) || is_nil(env, call1(env, "user-ptrp", v)))
    return nullptr;
  return static_cast<Db *>(env->get_user_ptr(env, v));
}

/* ------------------------------------------------------------------ */
/* xapian--open                                                        */
/* ------------------------------------------------------------------ */

emacs_value Fopen(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                  void *) noexcept
{
  if (nargs < 1 || !is_string(env, args[0])) {
    signal_error(env, "xapian-open: PATH must be a string");
    return enil(env);
  }
  std::string path = to_std_string(env, args[0]);
  bool create      = (nargs > 1) && !is_nil(env, args[1]);
  try {
    int flags = create ? Xapian::DB_CREATE_OR_OPEN : Xapian::DB_OPEN;
    Xapian::WritableDatabase db(path, flags);
    return env->make_user_ptr(env, db_finalizer, new Db(std::move(db)));
  } catch (const Xapian::Error &e) {
    signal_error(env, "xapian-open: " + e.get_description());
    return enil(env);
  } catch (const std::exception &e) {
    signal_error(env, "xapian-open: " + std::string(e.what()));
    return enil(env);
  }
}

/* ------------------------------------------------------------------ */
/* xapian--set-fields                                                  */
/* ------------------------------------------------------------------ */

emacs_value Fset_fields(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                        void *) noexcept
{
  Db *db = (nargs > 0) ? get_db(env, args[0]) : nullptr;
  if (!db) {
    signal_error(env, "xapian-set-fields: not a Xapian database");
    return enil(env);
  }
  std::vector<Field> fields;
  emacs_value cur = (nargs > 1) ? args[1] : enil(env);
  while (!is_nil(env, cur)) {
    emacs_value spec = call1(env, "car", cur);
    Field f;
    emacs_value v;
    if (plist_get(env, spec, ":name", &v))
      f.name = as_string(env, v);
    f.key = f.name;
    if (plist_get(env, spec, ":key", &v)) {
      std::string k = as_string(env, v);
      if (!k.empty()) f.key = k;
    }
    if (plist_get(env, spec, ":prefix", &v))
      f.prefix = as_string(env, v);
    if (plist_get(env, spec, ":index", &v)) {
      std::string m = as_string(env, v);
      if (m == "exact")          f.index = IndexMode::Exact;
      else if (m == "substring") f.index = IndexMode::Substring;
      else                       f.index = IndexMode::Text;
    }
    if (plist_get(env, spec, ":query", &v)) {
      std::string m = as_string(env, v);
      f.query = (m == "filter") ? QueryMode::Filter : QueryMode::Content;
    }
    if (plist_get(env, spec, ":stem", &v))
      f.stem = !is_nil(env, v);
    if (plist_get(env, spec, ":slot", &v))
      f.slot = static_cast<int>(env->extract_integer(env, v));
    if (!f.name.empty())
      fields.push_back(f);
    cur = call1(env, "cdr", cur);
  }
  std::string stem_name = (nargs > 2) ? as_string(env, args[2]) : "english";
  try { db->stem = Xapian::Stem(stem_name); }
  catch (const Xapian::Error &) { db->stem = Xapian::Stem("none"); }
  db->fields = std::move(fields);

  if (debug_enabled()) {
    for (const Field &f : db->fields)
      ::fprintf(stderr,
                "xapian: field name=%s key=%s prefix=%s index=%d query=%d stem=%d slot=%d\n",
                f.name.c_str(), f.key.c_str(), f.prefix.c_str(),
                static_cast<int>(f.index), static_cast<int>(f.query),
                static_cast<int>(f.stem), f.slot);
  }
  return et(env);
}

/* ------------------------------------------------------------------ */
/* xapian-add                                                          */
/* ------------------------------------------------------------------ */

emacs_value Fadd(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                 void *) noexcept
{
  if (nargs < 2) {
    signal_error(env, "xapian-add: DB and PLIST required");
    return enil(env);
  }
  Db *db = get_db(env, args[0]);
  if (!db) {
    signal_error(env, "xapian-add: not a Xapian database");
    return enil(env);
  }
  emacs_value plist = args[1];
  emacs_value idv;
  if (!plist_get(env, plist, ":id", &idv) || !is_string(env, idv)) {
    signal_error(env, "xapian-add: record needs a string :id");
    return enil(env);
  }
  std::string id = to_std_string(env, idv);

  try {
    Xapian::Document doc;
    Xapian::TermGenerator tg;
    tg.set_stemmer(db->stem);
    tg.set_document(doc);

    for (const Field &f : db->fields) {
      std::string key = ":" + f.key;
      emacs_value v;
      if (!plist_get(env, plist, key.c_str(), &v))
        continue;
      std::vector<std::string> values = as_strings(env, v);
      for (const std::string &s : values)
        index_value(doc, tg, f, s);
      if (f.slot >= 0 && !values.empty())
        doc.add_value(static_cast<Xapian::valueno>(f.slot), values[0]);
    }

    /* The whole plist, verbatim, so search returns it intact.  Prefer
       the Lisp serialiser, which binds print-length and print-level and
       so cannot truncate a long docstring. */
    emacs_value ser = sym(env, "xapian--serialize");
    emacs_value printed =
      is_nil(env, env->funcall(env, sym(env, "fboundp"), 1, &ser))
        ? call1(env, "prin1-to-string", plist)
        : call1(env, "xapian--serialize", plist);
    doc.set_data(to_std_string(env, printed));

    doc.add_boolean_term("Q" + id);
    doc.add_value(0, id);
    db->db.replace_document("Q" + id, doc);

    if (debug_enabled()) {
      std::string terms;
      for (Xapian::TermIterator t = doc.termlist_begin();
           t != doc.termlist_end(); ++t) {
        if (!terms.empty()) terms += " ";
        terms += *t;
      }
      ::fprintf(stderr, "xapian: add %s terms=[%s]\n",
                id.c_str(), terms.c_str());
    }
    return mkstring(env, id);
  } catch (const Xapian::Error &e) {
    signal_error(env, "xapian-add: " + e.get_description());
    return enil(env);
  } catch (const std::exception &e) {
    signal_error(env, "xapian-add: " + std::string(e.what()));
    return enil(env);
  }
}

/* ------------------------------------------------------------------ */
/* delete / flush / revision / uuid / metadata / ids                   */
/* ------------------------------------------------------------------ */

emacs_value Fdelete(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                    void *) noexcept
{
  if (nargs < 2 || !is_string(env, args[1])) {
    signal_error(env, "xapian-delete: DB and string ID required");
    return enil(env);
  }
  Db *db = get_db(env, args[0]);
  if (!db) {
    signal_error(env, "xapian-delete: not a Xapian database");
    return enil(env);
  }
  std::string id = to_std_string(env, args[1]);
  try {
    db->db.delete_document("Q" + id);
    return et(env);
  } catch (const Xapian::DocNotFoundError &) {
    return enil(env);
  } catch (const Xapian::Error &e) {
    signal_error(env, "xapian-delete: " + e.get_description());
    return enil(env);
  }
}

emacs_value Fflush(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                   void *) noexcept
{
  Db *db = (nargs > 0) ? get_db(env, args[0]) : nullptr;
  if (!db) {
    signal_error(env, "xapian-flush: not a Xapian database");
    return enil(env);
  }
  try {
    db->db.commit();
    return env->make_integer(env, static_cast<intmax_t>(db->db.get_revision()));
  } catch (const Xapian::Error &e) {
    signal_error(env, "xapian-flush: " + e.get_description());
    return enil(env);
  }
}

emacs_value Frevision(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                      void *) noexcept
{
  Db *db = (nargs > 0) ? get_db(env, args[0]) : nullptr;
  if (!db) {
    signal_error(env, "xapian-revision: not a Xapian database");
    return enil(env);
  }
  return env->make_integer(env, static_cast<intmax_t>(db->db.get_revision()));
}

emacs_value Fuuid(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                  void *) noexcept
{
  Db *db = (nargs > 0) ? get_db(env, args[0]) : nullptr;
  if (!db) {
    signal_error(env, "xapian-uuid: not a Xapian database");
    return enil(env);
  }
  return mkstring(env, db->db.get_uuid());
}

emacs_value Fmetadata(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                      void *) noexcept
{
  Db *db = (nargs > 0) ? get_db(env, args[0]) : nullptr;
  if (!db || nargs < 2) {
    signal_error(env, "xapian-metadata: DB and KEY required");
    return enil(env);
  }
  std::string key = as_string(env, args[1]);
  try {
    std::string v = db->db.get_metadata(key);
    return v.empty() ? enil(env) : mkstring(env, v);
  } catch (const Xapian::Error &) {
    return enil(env);
  }
}

emacs_value Fset_metadata(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                          void *) noexcept
{
  Db *db = (nargs > 0) ? get_db(env, args[0]) : nullptr;
  if (!db || nargs < 3) {
    signal_error(env, "xapian-set-metadata: DB, KEY and VALUE required");
    return enil(env);
  }
  try {
    db->db.set_metadata(as_string(env, args[1]), as_string(env, args[2]));
    return et(env);
  } catch (const Xapian::Error &e) {
    signal_error(env, "xapian-set-metadata: " + e.get_description());
    return enil(env);
  }
}

/* Every committed record id, sorted, by walking the Q postings. */
emacs_value Fids(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                 void *) noexcept
{
  Db *db = (nargs > 0) ? get_db(env, args[0]) : nullptr;
  if (!db) {
    signal_error(env, "xapian-ids: not a Xapian database");
    return enil(env);
  }
  try {
    std::vector<std::string> ids;
    for (Xapian::PostingIterator it = db->db.postlist_begin("Q");
         it != db->db.postlist_end("Q"); ++it) {
      Xapian::Document doc = db->db.get_document(*it);
      for (Xapian::TermIterator t = doc.termlist_begin();
           t != doc.termlist_end(); ++t) {
        const std::string term = *t;
        if (!term.empty() && term[0] == 'Q') {
          ids.push_back(term.substr(1));
          break;
        }
      }
    }
    std::sort(ids.begin(), ids.end());
    emacs_value list = enil(env);
    for (auto it = ids.rbegin(); it != ids.rend(); ++it) {
      emacs_value s = mkstring(env, *it);
      emacs_value cons_args[2] = { s, list };
      list = env->funcall(env, sym(env, "cons"), 2, cons_args);
    }
    return list;
  } catch (const Xapian::Error &e) {
    signal_error(env, "xapian-ids: " + e.get_description());
    return enil(env);
  }
}

/* ------------------------------------------------------------------ */
/* xapian--start-search                                                */
/* ------------------------------------------------------------------ */

emacs_value Fstart_search(emacs_env *env, ptrdiff_t nargs, emacs_value *args,
                          void *) noexcept
{
  if (nargs < 2 || !is_string(env, args[1])) {
    signal_error(env, "xapian--start-search: DB and string QUERY required");
    return enil(env);
  }
  Db *db = get_db(env, args[0]);
  if (!db) {
    signal_error(env, "xapian--start-search: not a Xapian database");
    return enil(env);
  }
  std::string query = to_std_string(env, args[1]);
  intmax_t limit    = (nargs > 2) ? env->extract_integer(env, args[2]) : 200;
  if (limit <= 0)
    limit = 200;
  if (nargs < 4 || !is_string(env, args[3])) {
    signal_error(env, "xapian--start-search: socket path required");
    return enil(env);
  }
  std::string sock = to_std_string(env, args[3]);
  if (sock.size() >= sizeof(sockaddr_un::sun_path)) {
    signal_error(env, "xapian--start-search: socket path too long");
    return enil(env);
  }

  std::string sort_mode =
    (nargs > 4 && is_string(env, args[4])) ? to_std_string(env, args[4])
                                           : "relevance";
  intmax_t sort_slot = (nargs > 5 && !is_nil(env, args[5]))
                         ? env->extract_integer(env, args[5])
                         : -1;
  bool sort_reverse = (nargs > 6) && !is_nil(env, args[6]);

  int lfd = ::socket(AF_UNIX, SOCK_STREAM, 0);
  if (lfd < 0) {
    signal_error(env, "xapian--start-search: socket() failed");
    return enil(env);
  }
  sockaddr_un addr{};
  addr.sun_family = AF_UNIX;
  std::strncpy(addr.sun_path, sock.c_str(), sizeof(addr.sun_path) - 1);
  ::unlink(sock.c_str());
  if (::bind(lfd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0 ||
      ::listen(lfd, 1) != 0) {
    ::close(lfd);
    signal_error(env, "xapian--start-search: bind/listen failed");
    return enil(env);
  }

  Xapian::Database snapshot = db->db;
  std::vector<Field> fields  = db->fields;
  Xapian::Stem       stem    = db->stem;

  std::thread th([snapshot, fields, stem, query, limit, lfd,
                  sort_mode, sort_slot, sort_reverse]() mutable {
    int fd = ::accept(lfd, nullptr, nullptr);
    ::close(lfd);
    if (fd < 0)
      return;
    FILE *out = ::fdopen(fd, "wb");
    if (!out) {
      ::close(fd);
      return;
    }
    try {
      Xapian::QueryParser qp;
      qp.set_stemmer(stem);
      qp.set_stemming_strategy(Xapian::QueryParser::STEM_SOME);
      qp.set_default_op(Xapian::Query::OP_OR);
      for (const Field &f : fields) {
        if (f.name.empty() || f.prefix.empty())
          continue;
        if (f.query == QueryMode::Filter)
          qp.add_boolean_prefix(f.name, f.prefix);
        else
          qp.add_prefix(f.name, f.prefix);
      }

      std::string prepared = prestem_query(query, fields, stem);
      Xapian::Query q = prepared.empty()
                          ? Xapian::Query::MatchAll
                          : qp.parse_query(prepared);

      if (debug_enabled())
        ::fprintf(stderr, "xapian: query='%s' prepared='%s' parsed=%s sort=%s/%ld/%d\n",
                  query.c_str(), prepared.c_str(), q.get_description().c_str(),
                  sort_mode.c_str(), (long)sort_slot, (int)sort_reverse);

      Xapian::Enquire enq(snapshot);
      enq.set_query(q);
      if (sort_slot >= 0) {
        Xapian::valueno slot = static_cast<Xapian::valueno>(sort_slot);
        if (sort_mode == "value")
          enq.set_sort_by_value(slot, sort_reverse);
        else if (sort_mode == "value_then_relevance")
          enq.set_sort_by_value_then_relevance(slot, sort_reverse);
        else if (sort_mode == "relevance_then_value")
          enq.set_sort_by_relevance_then_value(slot, sort_reverse);
      }
      Xapian::MSet mset = enq.get_mset(0, static_cast<Xapian::doccount>(limit));

      if (debug_enabled())
        ::fprintf(stderr, "xapian: %u matches\n",
                  static_cast<unsigned>(mset.get_matches_estimated()));

      for (Xapian::MSetIterator i = mset.begin(); i != mset.end(); ++i) {
        std::string data = i.get_document().get_data();
        ::fprintf(out, "%f\t%zu\n", i.get_weight(), data.size());
        ::fwrite(data.data(), 1, data.size(), out);
      }
      ::fprintf(out, "END\n");
    } catch (const Xapian::Error &e) {
      ::fprintf(out, "ERROR\t%s\n", e.get_description().c_str());
    } catch (...) {
      ::fprintf(out, "ERROR\tunknown failure\n");
    }
    ::fclose(out);
  });
  th.detach();

  return et(env);
}

/* ------------------------------------------------------------------ */
/* Registration                                                        */
/* ------------------------------------------------------------------ */

void bind(emacs_env *env, const char *name,
          emacs_value (*fn)(emacs_env *, ptrdiff_t, emacs_value *,
                            void *) noexcept,
          ptrdiff_t min_args, ptrdiff_t max_args, const char *doc)
{
  emacs_value f = env->make_function(env, min_args, max_args, fn, doc, nullptr);
  emacs_value args[2] = { sym(env, name), f };
  env->funcall(env, sym(env, "defalias"), 2, args);
}

} /* namespace */

extern "C" int emacs_module_init(struct emacs_runtime *ert)
{
  emacs_env *env = ert->get_environment(ert);

  bind(env, "xapian--open", Fopen, 1, 2,
       "Internal.  Open (or create) a Xapian database at PATH.");
  bind(env, "xapian--set-fields", Fset_fields, 1, 3,
       "Internal.  Declare DB's field spec and stemmer.");
  bind(env, "xapian-add", Fadd, 2, 2,
       "Index PLIST into DB, replacing any record with the same :id.");
  bind(env, "xapian-delete", Fdelete, 2, 2,
       "Remove the record with ID from DB.");
  bind(env, "xapian-flush", Fflush, 1, 1,
       "Commit pending changes to DB and return the new revision.");
  bind(env, "xapian-revision", Frevision, 1, 1,
       "Return DB's current revision number.");
  bind(env, "xapian-uuid", Fuuid, 1, 1,
       "Return DB's stable UUID.");
  bind(env, "xapian-metadata", Fmetadata, 2, 2,
       "Return DB's metadata for KEY, or nil.");
  bind(env, "xapian-set-metadata", Fset_metadata, 3, 3,
       "Set DB's metadata for KEY to VALUE.");
  bind(env, "xapian-ids", Fids, 1, 1,
       "Return the sorted list of committed record ids in DB.\n"
       "Uncommitted additions are not visible; call `xapian-flush' first.");
  bind(env, "xapian--start-search", Fstart_search, 2, 7,
       "Internal.  Run QUERY against DB, writing results to SOCKET.");

  emacs_value feat = sym(env, "xapian-module");
  env->funcall(env, sym(env, "provide"), 1, &feat);
  return 0;
}
