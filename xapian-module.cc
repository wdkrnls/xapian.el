/* xapian-module.cc --- a small, opinionated Xapian bridge for Emacs.
 *
 * Deliberately narrow: plists in, plists out.  All Xapian generality
 * (backends, comparators, facets, custom prefixes) stays hidden.
 *
 * Wire format from the search thread to Lisp, per record:
 *
 *     <score>\t<length>\n<length bytes of stored data>
 *
 * terminated by a line "END", or "ERROR\t<description>".
 */

#include <emacs-module.h>
#include <xapian.h>

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <string>
#include <thread>
#include <vector>
#include <unistd.h>
#include <chrono>
#include <cstring>
#include <sys/socket.h>
#include <sys/un.h>

extern "C" {
int plugin_is_GPL_compatible = 1;
}

namespace {

/* ------------------------------------------------------------------ */
/* Emacs plumbing                                                      */
/* ------------------------------------------------------------------ */

emacs_value sym(emacs_env *env, const char *name)
{
  return env->intern(env, name);
}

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

/* Coerce a Lisp string or symbol to a std::string.  "" for anything
   else, including nil. */
std::string class_name(emacs_env *env, emacs_value v)
{
  if (is_nil(env, v))               return std::string();
  if (is_string(env, v))            return to_std_string(env, v);
  if (!is_nil(env, call1(env, "symbolp", v)))
    return to_std_string(env, call1(env, "symbol-name", v));
  return std::string();
}

/* Walk a plist looking for KEY.  Returns false if absent. */
bool plist_get(emacs_env *env, emacs_value plist, const char *key,
               emacs_value *out)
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
/* Database handle                                                     */
/* ------------------------------------------------------------------ */

struct Db {
  Xapian::WritableDatabase db;
  explicit Db(Xapian::WritableDatabase d) : db(std::move(d)) {}
};

void db_finalizer(void *ptr) noexcept { delete static_cast<Db *>(ptr); }

Db *get_db(emacs_env *env, emacs_value v)
{
  if (is_nil(env, v))
    return nullptr;
  if (is_nil(env, call1(env, "user-ptrp", v)))
    return nullptr;
  return static_cast<Db *>(env->get_user_ptr(env, v));
}

/* ------------------------------------------------------------------ */
/* xapian-open                                                         */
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
    tg.set_stemmer(Xapian::Stem("english"));
    tg.set_document(doc);

    emacs_value v;

    /* Free text.  The first one present wins. */
    for (const char *key : { ":body", ":text", ":content" }) {
      if (plist_get(env, plist, key, &v) && is_string(env, v)) {
        tg.index_text(to_std_string(env, v));
        break;
      }
    }

    if (plist_get(env, plist, ":title", &v) && is_string(env, v))
      tg.index_text(to_std_string(env, v), 1, "S");

    if (plist_get(env, plist, ":author", &v) && is_string(env, v))
      tg.index_text(to_std_string(env, v), 1, "A");

    if (plist_get(env, plist, ":date", &v) && is_string(env, v)) {
      std::string date = to_std_string(env, v);
      tg.index_text(date, 1, "D");
      doc.add_value(2, date);            /* sortable */
    }

    /* :type is one class symbol, or a list of them.  Each becomes a
       boolean term K<class>, which is what the search filter matches;
       the first also goes into value slot 1. */
    if (plist_get(env, plist, ":type", &v) && !is_nil(env, v)) {
      std::vector<std::string> classes;
      if (is_string(env, v) || !is_nil(env, call1(env, "symbolp", v))) {
        classes.push_back(class_name(env, v));
      } else {
        emacs_value cur = v;
        while (!is_nil(env, cur)) {
          std::string c = class_name(env, call1(env, "car", cur));
          if (!c.empty())
            classes.push_back(c);
          cur = call1(env, "cdr", cur);
        }
      }
      for (const std::string &c : classes)
        doc.add_boolean_term("K" + c);
      if (!classes.empty())
        doc.add_value(1, classes[0]);
    }

    if (plist_get(env, plist, ":tags", &v) && !is_nil(env, v)) {
      emacs_value cur = v;
      while (!is_nil(env, cur)) {
        emacs_value tag = call1(env, "car", cur);
        if (is_string(env, tag)) {
          std::string ts = to_std_string(env, tag);
          doc.add_boolean_term("X" + ts);
          tg.index_text(ts, 1, "X");
        }
        cur = call1(env, "cdr", cur);
      }
    }

    /* The whole plist, verbatim, so search returns it intact.  Prefer
       the Lisp serializer when available, since it binds print-length
       and print-level and so cannot truncate a long docstring. */
    emacs_value ser = sym(env, "xapian--serialize");
    emacs_value printed =
      is_nil(env, env->funcall(env, sym(env, "fboundp"), 1, &ser))
        ? call1(env, "prin1-to-string", plist)
        : call1(env, "xapian--serialize", plist);
    doc.set_data(to_std_string(env, printed));

    doc.add_boolean_term("Q" + id);
    doc.add_value(0, id);

    db->db.replace_document("Q" + id, doc);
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
/* xapian-delete / flush / revision / uuid                             */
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

/* ------------------------------------------------------------------ */
/* xapian--start-search                                                */
/*                                                                     */
/* Returns the read end of a pipe.  A detached thread runs the query   */
/* and writes the wire format above to the write end, then closes it.  */
/* The thread touches no Emacs state.                                  */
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

  std::vector<std::string> filter;
  if (nargs > 3 && !is_nil(env, args[3])) {
    emacs_value cur = args[3];
    while (!is_nil(env, cur)) {
      std::string c = class_name(env, call1(env, "car", cur));
      if (!c.empty())
        filter.push_back(c);
      cur = call1(env, "cdr", cur);
    }
  }

  if (nargs < 5 || !is_string(env, args[4])) {
    signal_error(env, "xapian--start-search: socket path required");
    return enil(env);
  }
  std::string sock = to_std_string(env, args[4]);

  /* Bind and listen here, on the main thread, so the socket is ready
     before Lisp connects. */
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

  std::thread th([snapshot, query, limit, filter, lfd]() mutable {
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
      qp.set_stemmer(Xapian::Stem("english"));
      qp.set_stemming_strategy(Xapian::QueryParser::STEM_SOME);
      qp.set_default_op(Xapian::Query::OP_OR);
      qp.add_prefix("title",  "S");
      qp.add_prefix("author", "A");
      qp.add_prefix("date",   "D");
      qp.add_prefix("tag",    "X");

      Xapian::Query q = query.empty()
                          ? Xapian::Query::MatchAll
                          : qp.parse_query(query);
      if (!filter.empty()) {
        Xapian::Query fq("K" + filter[0]);
        for (size_t i = 1; i < filter.size(); ++i)
          fq = Xapian::Query(Xapian::Query::OP_AND, fq,
                             Xapian::Query("K" + filter[i]));
        q = Xapian::Query(Xapian::Query::OP_AND, q, fq);
      }

      Xapian::Enquire enq(snapshot);
      enq.set_query(q);
      Xapian::MSet mset = enq.get_mset(0, static_cast<Xapian::doccount>(limit));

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

  bind(env, "xapian-open", Fopen, 1, 2,
       "Open (or create) a Xapian database at PATH.\n"
       "With CREATE non-nil, create it if it does not exist.");
  bind(env, "xapian-add", Fadd, 2, 2,
       "Index PLIST into DB, replacing any record with the same :id.\n"
       "Returns the record's id.");
  bind(env, "xapian-delete", Fdelete, 2, 2,
       "Remove the record with ID from DB.  Returns non-nil if found.");
  bind(env, "xapian-flush", Fflush, 1, 1,
       "Commit pending changes to DB and return the new revision.");
  bind(env, "xapian-revision", Frevision, 1, 1,
       "Return DB's current revision number.");
  bind(env, "xapian-uuid", Fuuid, 1, 1,
       "Return DB's stable UUID.");
  bind(env, "xapian--start-search", Fstart_search, 2, 5,
       "Internal.  Run QUERY against DB, writing results to SOCKET.");

  emacs_value feat = sym(env, "xapian-module");
  env->funcall(env, sym(env, "provide"), 1, &feat);
  return 0;
}
