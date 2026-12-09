-- fixture: fresh
-- phase T: busy_timeout — PDO opens with sqlite3_busy_timeout(db, 60000)
-- (PDO::ATTR_TIMEOUT 60 s); Laravel sets `busy_timeout` from config
PRAGMA busy_timeout;
PRAGMA busy_timeout = 250;
PRAGMA busy_timeout;
PRAGMA busy_timeout = 0;
PRAGMA busy_timeout;
PRAGMA busy_timeout = -5;
PRAGMA busy_timeout;
PRAGMA busy_timeout(1500);
PRAGMA busy_timeout;
