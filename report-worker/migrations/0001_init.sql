CREATE TABLE tickets (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ticket_number TEXT NOT NULL UNIQUE,
  created_at TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'resolved')),
  description TEXT NOT NULL,
  contact_email TEXT,
  image_data BLOB,
  image_mime TEXT,
  image_size INTEGER,
  ip_hash TEXT NOT NULL
);

CREATE INDEX idx_tickets_created_at ON tickets (created_at DESC);
CREATE INDEX idx_tickets_ip_hash_created_at ON tickets (ip_hash, created_at);
