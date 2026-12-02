#include "shim.h"
#define SQLITE_ERROR 1
int nessie_linux_sqlite_shim_marker(void) { return 0; }
int sqlite3_snapshot_get(void *db, const char *schema, void **out) { return SQLITE_ERROR; }
int sqlite3_snapshot_open(void *db, const char *schema, void *snap) { return SQLITE_ERROR; }
void sqlite3_snapshot_free(void *snap) {}
int sqlite3_snapshot_cmp(void *a, void *b) { return 0; }
