// Linux-only build shim: Ubuntu's SQLite is built without SQLITE_ENABLE_SNAPSHOT, but GRDB links these symbols.
// Not linked on macOS (the system SQLite has them). The demo never uses snapshots.
int nessie_linux_sqlite_shim_marker(void);
