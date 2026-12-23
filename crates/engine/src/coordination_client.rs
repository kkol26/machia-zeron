//! Typed HTTP client connecting Rust engine to ProjectRoom M2.5–M8 endpoints.

use reqwest::Method;
use serde_json::Value;

use crate::auth::Auth;

#[derive(Clone)]
pub struct CoordinationClient {
    pub(crate) paths_read: bool,
    pub(crate) account: Option<String>,
    http: reqwest::Client,
    base_url: String,
    org_id: String,
    project_id: String,
}

impl CoordinationClient {
    pub fn new(base_url: impl Into<String>, org_id: impl Into<String>, project_id: impl Into<String>) -> Self {
        Self {
            paths_read: true,
            account: None,
            http: reqwest::Client::builder()
                .redirect(reqwest::redirect::Policy::none())
                .timeout(std::time::Duration::from_secs(10))
                .build()
                .expect("coordination HTTP client"),
            base_url: base_url.into().trim_end_matches('/').to_owned(),
            org_id: org_id.into(),
            project_id: project_id.into(),
        }
    }

    pub(crate) fn project_id(&self) -> &str {
        &self.project_id
    }

    pub(crate) async fn pages<T: serde::de::DeserializeOwned>(&self, auth: &Auth, route: &str) -> Result<Vec<T>, String> {
        #[derive(serde::Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Page<T> {
            items: Vec<T>,
            next_cursor: Option<String>,
            total: usize,
        }
        let mut rows = Vec::new();
        let mut total = None;
        loop {
            let path = format!("{route}?limit=200&cursor={}", rows.len());
            let page: Page<T> = serde_json::from_value(self.request(auth, Method::GET, &path, None).await?)
                .map_err(|e| format!("{route}: {e}"))?;
            if *total.get_or_insert(page.total) != page.total {
                return Err(format!("{route}: page count changed"));
            }
            let before = rows.len();
            rows.extend(page.items);
            match page.next_cursor {
                None if rows.len() == page.total => return Ok(rows),
                Some(next) if rows.len() > before && rows.len() < page.total && next == rows.len().to_string() => {}
                _ => return Err(format!("{route}: incomplete page")),
            }
        }
    }

    fn url(&self, route: &str) -> String {
        format!(
            "{}/project-tasks/{}/{}/{}",
            self.base_url,
            self.org_id,
            self.project_id,
            route.trim_start_matches('/')
        )
    }

    pub async fn request(
        &self,
        auth: &Auth,
        method: Method,
        route: &str,
        body: Option<&Value>,
    ) -> Result<Value, String> {
        let token = auth
            .access_token()
            .await
            .map_err(|e| format!("auth token unavailable: {e}"))?;
        if self.account.as_ref().is_some_and(|a| auth.user_id().as_ref() != Some(a)) {
            return Err("sharing account changed".into());
        }
        let mut req = self.http.request(method, self.url(route)).bearer_auth(token);
        if let Some(payload) = body {
            req = req.json(payload);
        }
        let resp = req.send().await.map_err(|e| e.to_string())?;
        let status = resp.status();
        let val: Value = resp
            .json()
            .await
            .map_err(|e| format!("invalid JSON response ({status}): {e}"))?;
        if !status.is_success() {
            return Err(format!("project room {status}: {val}"));
        }
        Ok(val)
    }

    pub async fn publish_scope(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "activity/publish", Some(payload)).await
    }

    pub async fn release_scope(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "activity/release", Some(payload)).await
    }

    pub async fn list_activity(&self, auth: &Auth) -> Result<Value, String> {
        self.request(auth, Method::GET, "activity", None).await
    }

    pub async fn check_drift(&self, auth: &Auth, repository: &str, target_ref: &str, base_revision: &str) -> Result<Value, String> {
        let route = format!(
            "activity/drift?repository={repository}&targetRef={target_ref}&baseRevision={base_revision}"
        );
        self.request(auth, Method::GET, &route, None).await
    }

    pub async fn post_initiative(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "initiatives", Some(payload)).await
    }

    pub async fn post_decision(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "decisions", Some(payload)).await
    }

    pub async fn vote_decision(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "decisions/vote", Some(payload)).await
    }

    pub async fn claim_grant(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "grants/claim", Some(payload)).await
    }

    pub async fn renew_grant(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "grants/renew", Some(payload)).await
    }

    pub async fn settle_grant(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "grants/settle", Some(payload)).await
    }

    pub async fn upload_checkpoint(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "checkpoints", Some(payload)).await
    }

    pub async fn download_checkpoint_artifact(&self, auth: &Auth, checkpoint_id: &str) -> Result<Value, String> {
        self.request(auth, Method::GET, &format!("checkpoints/{checkpoint_id}/artifact"), None).await
    }

    pub async fn publish_symbol_delta(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "symbols", Some(payload)).await
    }

    pub async fn record_receipt(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "receipts", Some(payload)).await
    }

    pub async fn release_dependent(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "receipts/release-dependent", Some(payload)).await
    }

    pub async fn provision(&self, auth: &Auth, project_name: &str) -> Result<Value, String> {
        self.request(
            auth,
            Method::POST,
            "provision",
            Some(&serde_json::json!({ "projectName": project_name })),
        )
        .await
    }

    pub async fn get_rollout(&self, auth: &Auth) -> Result<Value, String> {
        self.request(auth, Method::GET, "rollout", None).await
    }

    pub async fn set_rollout(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::PUT, "rollout", Some(payload)).await
    }

    pub async fn list_board_cards(&self, auth: &Auth) -> Result<Value, String> {
        self.request(auth, Method::GET, "board/cards", None).await
    }

    pub async fn publish_board_card(&self, auth: &Auth, payload: &Value) -> Result<Value, String> {
        self.request(auth, Method::POST, "board/cards", Some(payload)).await
    }

    pub async fn list_decisions(&self, auth: &Auth, active_only: bool, include_history: bool) -> Result<Value, String> {
        let route = format!(
            "decisions?activeOnly={}&history={}",
            if active_only { "1" } else { "0" },
            if include_history { "1" } else { "0" }
        );
        self.request(auth, Method::GET, &route, None).await
    }

    pub async fn list_symbols(&self, auth: &Auth, track_id: Option<&str>) -> Result<Value, String> {
        let route = match track_id {
            Some(t) => format!("symbols?trackId={t}"),
            None => "symbols".to_owned(),
        };
        self.request(auth, Method::GET, &route, None).await
    }

    pub async fn list_receipts(&self, auth: &Auth) -> Result<Value, String> {
        self.request(auth, Method::GET, "receipts", None).await
    }
}
