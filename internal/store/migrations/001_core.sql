CREATE TABLE events(
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL CHECK(kind IN('auth','file','process')),
  severity INTEGER NOT NULL CHECK(severity BETWEEN 0 AND 10),
  message TEXT NOT NULL CHECK(length(CAST(message AS BLOB)) <= 4096),
  artifact TEXT,
  created_at TEXT NOT NULL
);

CREATE TABLE decisions(
  event_id TEXT PRIMARY KEY REFERENCES events(id),
  action TEXT NOT NULL CHECK(action IN('observe','review')),
  reason TEXT NOT NULL CHECK(reason IN('low_severity','high_severity')),
  created_at TEXT NOT NULL
);

CREATE TABLE audit(
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  request_id TEXT NOT NULL,
  actor_id TEXT NOT NULL,
  action TEXT NOT NULL,
  target_id TEXT NOT NULL,
  outcome TEXT NOT NULL,
  details_hash TEXT NOT NULL,
  created_at TEXT NOT NULL
);
