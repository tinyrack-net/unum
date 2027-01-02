use super::*;

pub(super) async fn ask_user(turn: &Turn<'_>, args: &Value) -> Result<String> {
    let request = questions::request(args)?;
    let answer = turn.conv.ask(request.clone()).await;
    questions::result(&request, answer)
}

#[test]
fn credential_form_checks_scope_before_asking() {
    let request = |kind: &str, origin: &str| {
        credential_request(&json!({"kind": kind, "name": "Mail", "origins": [origin]}))
    };
    for kind in ["login", "api_token"] {
        let (_, form) = request(kind, "tls://Mail.Example:993").unwrap();
        assert!(
            matches!(form, RequestKind::Credential { origins, sign_in: false, .. } if origins == ["tls://mail.example:993"])
        );
        assert!(request(kind, "tls://mail.example").is_err());
    }
    for kind in ["oauth", "browser_state"] {
        assert!(request(kind, "tls://mail.example:993").is_err());
    }
}

#[test]
fn credential_hints_are_optional_ordered_and_validated() {
    let spec = user_tools().into_iter().find(|t| t.function.name == "request_credential").unwrap();
    assert_eq!(spec.function.parameters["required"], json!(["name", "kind"]));
    let mut args = json!({"kind":"api_token", "name":"Mail"});
    let form = |args: &Value| {
        let (_, RequestKind::Credential { origins, .. }) = credential_request(args).unwrap() else {
            unreachable!()
        };
        origins
    };
    assert!(spec.function.parameters["properties"].get("origin").is_none());
    assert!(form(&args).is_empty());
    args["origin"] = json!("https://old.example");
    assert!(credential_request(&args).is_err());
    args["origins"] = json!(["https://mail.example"]);
    assert!(credential_request(&args).is_err());
    args["origin"] = Value::Null;
    assert!(credential_request(&args).is_err());
    args.as_object_mut().unwrap().remove("origin");
    args["origins"] = json!([]);
    assert!(form(&args).is_empty());
    args["origins"] = json!(["https://Mail.Example/path", "tls://Mail.Example:993", "https://mail.example"]);
    assert_eq!(form(&args), ["https://mail.example", "tls://mail.example:993"]);
    args["origins"] = json!(["https://mail.example", "tls://mail.example"]);
    assert!(credential_request(&args).is_err());
}

fn credential_request(args: &Value) -> Result<(String, RequestKind)> {
    #[derive(Deserialize)]
    struct F {
        name: String,
        label: String,
        #[serde(default)]
        secret: Option<bool>,
        #[serde(default)]
        optional: bool,
    }
    #[derive(Deserialize)]
    struct A {
        name: String,
        #[serde(default)]
        origins: Vec<String>,
        kind: SecretKind,
        #[serde(default)]
        fields: Vec<F>,
    }
    if args.get("origin").is_some() {
        bail!("origin is not supported; use origins instead");
    }
    let a: A = serde_json::from_value(args.clone()).context("invalid arguments")?;
    if !matches!(a.kind, SecretKind::Login | SecretKind::ApiToken) {
        bail!("only login and api_token credentials can be requested");
    }
    let mut origins = Vec::new();
    for hint in a.origins {
        let canonical = vault::credential_origin(a.kind, &hint)
            .context("expected an http(s) URL or explicit tls://hostname:port")?;
        if !origins.contains(&canonical) {
            origins.push(canonical);
        }
    }
    let field = |name: &str, label: &str, secret: bool, optional: bool| CredentialField {
        name: name.into(),
        label: label.into(),
        secret,
        optional,
    };
    let fields = if a.kind == SecretKind::Login || a.fields.is_empty() {
        match a.kind {
            SecretKind::Login => vec![
                field("username", "Username or email", false, false),
                field("password", "Password", true, false),
            ],
            _ => vec![field("token", "API token", true, false)],
        }
    } else {
        a.fields
            .into_iter()
            .map(|f| {
                // Anything that is not obviously an identifier is masked.
                let secret = f.secret.unwrap_or(!matches!(f.name.as_str(), "username" | "email" | "user"));
                field(&f.name, &f.label, secret, f.optional)
            })
            .collect()
    };
    let request = RequestKind::Credential {
        name: a.name.clone(),
        origins,
        fields,
        sign_in: false,
        secret_kind: a.kind,
    };
    Ok((a.name, request))
}

pub(super) async fn request_credential(turn: &Turn<'_>, args: &Value) -> Result<String> {
    let (name, request) = credential_request(args)?;
    match turn.conv.ask(request).await {
        Some(Answer::Stored(id)) => Ok(format!(
            "The user stored the credential for {} in Vault as secret {id}. You cannot read it; pass this id to tools that use it.",
            name
        )),
        Some(_) => Ok("The user declined to provide the credential.".into()),
        None => bail!("cancelled"),
    }
}
