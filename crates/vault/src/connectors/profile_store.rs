//! Browser state transactions, not general credential operations.
use crate::{BTreeMap, SecretKind, Store, Uuid};
use anyhow::Result;
impl Store {
    // The namespace is metadata, not part of the sealed row's AAD. Move it from
    // names to IDs together with the encrypted index, never opening site data.
    pub(crate) async fn identify_profiles(
        &self,
        index: Uuid,
        fields: &BTreeMap<String, String>,
        ids: &[(String, Uuid)],
    ) -> Result<()> {
        let mut tx = self.pool.begin().await?;
        for (name, id) in ids {
            sqlx::query("UPDATE connector_registrations SET registration = $3 || substr(registration, length($2) + 1) WHERE secret_id IN (SELECT id FROM secrets WHERE owner_id=$1 AND kind='browser_state') AND substr(registration, 1, length($2)) = $2")
                .bind(self.owner.to_string()).bind(format!("profile:{name}:")).bind(format!("profile:{id}:")).execute(&mut *tx).await?;
        }
        self.write_fields(&mut tx, index, SecretKind::BrowserState, fields).await?;
        tx.commit().await?;
        Ok(())
    }

    pub(crate) async fn has_site_data(&self, profile: &str) -> Result<bool> {
        let row = sqlx::query("SELECT id FROM secrets JOIN connector_registrations ON secret_id=id WHERE owner_id = $1 AND kind = 'browser_state' AND substr(registration, 1, length($2)) = $2 LIMIT 1")
            .bind(self.owner.to_string()).bind(format!("profile:{profile}:")).fetch_optional(&self.pool).await?;
        Ok(row.is_some())
    }

    pub(crate) async fn purge_profile(
        &self,
        profile: Uuid,
        index: Option<(Uuid, BTreeMap<String, String>)>,
    ) -> Result<()> {
        let prefix = format!("profile:{profile}:");
        let mut tx = self.pool.begin().await?;
        sqlx::query("DELETE FROM secrets WHERE owner_id = $1 AND kind = 'browser_state' AND id IN (SELECT secret_id FROM connector_registrations WHERE substr(registration, 1, length($2)) = $2)")
            .bind(self.owner.to_string()).bind(prefix).execute(&mut *tx).await?;
        if let Some((id, fields)) = index {
            self.write_fields(&mut tx, id, SecretKind::BrowserState, &fields).await?;
        }
        tx.commit().await?;
        Ok(())
    }
    pub(crate) async fn reset_browser(&self) -> Result<()> {
        let mut tx = self.pool.begin().await?;
        sqlx::query("DELETE FROM secret_uses WHERE owner_id = $1 AND secret_id IN (SELECT id FROM secrets WHERE owner_id = $1 AND kind = 'browser_state')")
            .bind(self.owner.to_string()).execute(&mut *tx).await?;
        sqlx::query("DELETE FROM secrets WHERE owner_id = $1 AND kind = 'browser_state' AND id IN (SELECT secret_id FROM connector_registrations WHERE registration <> 'browser:profiles')")
            .bind(self.owner.to_string())
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        Ok(())
    }
}
