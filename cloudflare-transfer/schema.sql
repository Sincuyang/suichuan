PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS transfers (
  code TEXT PRIMARY KEY,
  status TEXT NOT NULL CHECK (status IN ('uploading', 'ready', 'downloading', 'downloaded', 'cancelled', 'expired')),
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  one_time INTEGER NOT NULL CHECK (one_time IN (0, 1)),
  manifest_json TEXT NOT NULL,
  completion_proof_hash TEXT NOT NULL,
  file_count INTEGER NOT NULL,
  total_chunks INTEGER NOT NULL,
  uploaded_chunks INTEGER NOT NULL DEFAULT 0,
  total_ciphertext_bytes INTEGER NOT NULL,
  download_requests INTEGER NOT NULL DEFAULT 0,
  downloaded_at INTEGER,
  updated_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_transfers_expiry ON transfers (expires_at, status);
CREATE INDEX IF NOT EXISTS idx_transfers_status ON transfers (status, updated_at);

CREATE TABLE IF NOT EXISTS transfer_files (
  transfer_code TEXT NOT NULL,
  file_id TEXT NOT NULL,
  file_index INTEGER NOT NULL,
  chunk_count INTEGER NOT NULL,
  ciphertext_bytes INTEGER NOT NULL,
  PRIMARY KEY (transfer_code, file_id),
  FOREIGN KEY (transfer_code) REFERENCES transfers(code) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_transfer_files_order ON transfer_files (transfer_code, file_index);

CREATE TABLE IF NOT EXISTS transfer_chunks (
  transfer_code TEXT NOT NULL,
  file_id TEXT NOT NULL,
  chunk_index INTEGER NOT NULL,
  ciphertext_size INTEGER NOT NULL,
  uploaded INTEGER NOT NULL DEFAULT 0 CHECK (uploaded IN (0, 1)),
  uploaded_at INTEGER,
  PRIMARY KEY (transfer_code, file_id, chunk_index),
  FOREIGN KEY (transfer_code, file_id) REFERENCES transfer_files(transfer_code, file_id) ON DELETE CASCADE
);
