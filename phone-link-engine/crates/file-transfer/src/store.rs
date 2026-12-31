//! The per-phone settings of file transfer, persisted (one row per phone store).

use rusqlite::OptionalExtension;

use phonelink_features::shared::db::{FeatureDb, StoreError};

/// The feature's name: its store and its notification ids (`file_transfer/…`).
pub const FEATURE: &str = "file_transfer";

pub const MIGRATIONS: &[&str] = &[
    "CREATE TABLE phone_state (
        id INTEGER PRIMARY KEY CHECK (id = 0),
        share_enabled INTEGER NOT NULL,
        received_files_folder TEXT,
        show_folder_setting INTEGER NOT NULL
    );",
    "ALTER TABLE phone_state ADD COLUMN files_permission_granted INTEGER NOT NULL DEFAULT 0;",
    "ALTER TABLE phone_state DROP COLUMN show_folder_setting;",
];

/// One phone's settings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhoneData {
    /// The per-phone *Share* toggle (default on); gates sending only.
    pub share_enabled: bool,
    /// Where received files go; `None` = the default folder.
    pub received_files_folder: Option<String>,
    /// The phone holds the files permission, as its last answers and publications said.
    pub files_permission_granted: bool,
}

impl Default for PhoneData {
    fn default() -> Self {
        Self { share_enabled: true, received_files_folder: None, files_permission_granted: false }
    }
}

pub(crate) fn load(db: &FeatureDb) -> Result<PhoneData, StoreError> {
    let row: Option<(bool, Option<String>, bool)> = db.read(|c| {
        c.query_row(
            "SELECT share_enabled, received_files_folder, files_permission_granted FROM phone_state WHERE id = 0",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .optional()
    })?;

    Ok(match row {
        None => PhoneData::default(),
        Some((share_enabled, received_files_folder, files_permission_granted)) => {
            PhoneData { share_enabled, received_files_folder, files_permission_granted }
        }
    })
}

pub(crate) fn save(db: &FeatureDb, data: &PhoneData) -> Result<(), StoreError> {
    db.transaction(|tx| -> Result<(), StoreError> {
        tx.execute(
            "INSERT INTO phone_state (id, share_enabled, received_files_folder, files_permission_granted)
             VALUES (0, ?1, ?2, ?3)
             ON CONFLICT (id) DO UPDATE SET share_enabled = excluded.share_enabled,
                 received_files_folder = excluded.received_files_folder,
                 files_permission_granted = excluded.files_permission_granted",
            rusqlite::params![data.share_enabled, data.received_files_folder, data.files_permission_granted],
        )
        .map(|_| ())
        .map_err(StoreError::from)
    })
}
