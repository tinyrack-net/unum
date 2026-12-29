use serde_json::json;
use unum_proto::runtime::Frame;

#[test]
fn generic_runtime_rejects_capsule_operations() {
    let req = json!({"live":true,"code":r#"
        const reply = JSON.parse(hostCall(JSON.stringify({net:{op:'close',id:1}})));
        const permissions = JSON.parse(hostCall(JSON.stringify({permissions:{}})));
        const auth = JSON.parse(hostCall(JSON.stringify({capsule_fetch:{alias:'mail',request:{url:'https://example.org'}}})));
        return [typeof capsuleNet, typeof capsuleVault, typeof capsulePermissions, !!reply.error, !!permissions.error, !!auth.error];
    "#});
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |_| panic!("unexpected call"));
    assert_eq!(out.result, json!(["undefined", "undefined", "undefined", true, true, true]));
}

#[test]
fn capsule_socket_protocol() {
    let req = json!({"live":true,"pod_db":"","code":r#"
        return (await import('./main.js')).default({net:capsuleNet,vault:capsuleVault});
    "#,"modules":{"main.js":r#"
        export default async ({net,vault}) => {
            const {username,password} = vault.get('mail');
            const auth = net.base64`${username}:${password}`;
            for (const value of [username, password, auth, net.bytes(password)]) {
                for (const convert of [String, JSON.stringify]) {
                    try { convert(value); } catch (e) { if (e instanceof TypeError) continue; }
                    throw Error('Unexpected secret conversion');
                }
            }
            const a = await net.connect({hostname:'example.org',port:443});
            const b = await net.connect({hostname:'example.org',port:25,tls:false});
            await b.startTls();
            await b.write`AUTH ${auth}\r\n`;
            await a.write(net.hex(net.bytes`x${new Uint8Array([0,255])}`));
            const line = await b.readLine();
            const bytes = await a.read(8), exact = await a.readExactly(1);
            const eof = await a.read();
            await a.close(); await b.close();
            return [line, bytes instanceof Uint8Array, [...bytes], [...exact], eof];
        }
    "#}});
    let credential = "mail";
    let frames = [
        (json!({"op":"connect","hostname":"example.org","port":443,"tls":true}),json!(1)),
        (json!({"op":"connect","hostname":"example.org","port":25,"tls":false}),json!(2)),
        (json!({"op":"startTls","id":2}),json!(null)),
        (json!({"op":"write","id":2,"data":["AUTH ",{"base64":["",{"credential":credential,"field":"username"},":",{"credential":credential,"field":"password"},""]},"\r\n"]}),json!(null)),
        (json!({"op":"write","id":1,"data":{"hex":["x",{"binary":"AP8="},""]}}),json!(null)),
        (json!({"op":"readLine","id":2}),json!("OK ✓")),
        (json!({"op":"read","id":1,"n":8}),json!("AP8=")),
        (json!({"op":"readExactly","id":1,"n":1}),json!("YQ==")),
        (json!({"op":"read","id":1}),json!(null)),
        (json!({"op":"close","id":1}),json!(null)),
        (json!({"op":"close","id":2}),json!(null)),
    ].into_iter();
    let frames = std::rc::Rc::new(std::cell::RefCell::new(frames));
    let pending = frames.clone();
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), move |frame| {
        let Frame::Net(args) = frame else { panic!("unexpected call") };
        let (expected, value) = frames.borrow_mut().next().unwrap();
        assert_eq!(args, expected);
        Some(json!({"value":value}).to_string())
    });
    assert_eq!(pending.borrow().len(), 0, "{:?}", out.error);
    assert_eq!(out.result, json!(["OK ✓", true, [0, 255], [97], null]), "{:?}", out.error);
}

#[test]
fn capsule_permissions_are_synchronous_and_lexical() {
    let req = json!({"live":true,"pod_db":"","code":r#"
        return (await import('./main.js')).default({permissions:capsulePermissions});
    "#,"modules":{"main.js":r#"
        export default ({permissions:p}) => [
            typeof capsulePermissions, typeof globalThis.permissions,
            p.hasCredential('mail'), p.hasCredential('send'),
            p.hasTool('send'), p.hasTool('mail'),
            p.hasNetwork('https://example.org'), p.hasNetwork('https://example.org.evil'),
            p.tool('send'), p.tool('read'), p.tool('blocked'), p.tool('toString'),
            p.network('https://example.org'), p.network('tls://mail.test:993'),
            p.network('tls://mail.test:465'), p.hasTool('read'), p.hasNetwork('tls://mail.test:993')
        ];
    "#}});
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |frame| {
        let Frame::Permissions(args) = frame else { panic!("unexpected call") };
        assert_eq!(args, json!({}));
        Some(
            json!({"value":{"credentials":["mail"],"tools":{"send":"allow","read":"ask","blocked":"deny"},"network":{"https://example.org":"allow","tls://mail.test:993":"ask"}}})
                .to_string(),
        )
    });
    assert_eq!(
        out.result,
        json!([
            "undefined",
            "undefined",
            true,
            false,
            true,
            false,
            true,
            false,
            "allow",
            "ask",
            "deny",
            "deny",
            "allow",
            "ask",
            "deny",
            false,
            false
        ]),
        "{:?}",
        out.error
    );
}

#[test]
fn capsule_fetch_separates_alias_from_request() {
    let req = json!({"live":true,"pod_db":"","code":r#"
        const url = 'https://example.org';
        const plain = await fetch(url);
        const auth = await fetch(url, {credential:'mail',method:'post',body:'hello'});
        return [plain.status, await auth.text()];
    "#});
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |frame| match frame {
        Frame::Fetch(request) => {
            assert!(request.credential.is_none());
            assert_eq!(request.method, "GET");
            Some(json!({"status":204,"body":""}).to_string())
        }
        Frame::CapsuleFetch { alias, request } => {
            assert_eq!(alias, "mail");
            assert!(request.credential.is_none());
            assert_eq!(request.url, "https://example.org");
            assert_eq!(request.method, "POST");
            assert_eq!(request.body.as_deref(), Some("hello"));
            Some(json!({"status":200,"body":"ok"}).to_string())
        }
        _ => panic!("unexpected call"),
    });
    assert_eq!(out.result, json!([204, "ok"]), "{:?}", out.error);
}

#[test]
fn generic_fetch_keeps_uuid_credential() {
    let req = json!({"live":true,"code":r#"
        return (await fetch('https://example.org', {credential:'00000000-0000-0000-0000-000000000001'})).ok;
    "#});
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |frame| {
        let Frame::Fetch(request) = frame else { panic!("unexpected call") };
        assert_eq!(request.credential.unwrap().as_u128(), 1);
        Some(json!({"status":200,"body":"ok"}).to_string())
    });
    assert_eq!(out.result, json!(true), "{:?}", out.error);
}
