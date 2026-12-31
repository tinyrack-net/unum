# Swift 호출 계약 (Bridge.h)
Security, CoreFoundation 및 staticlib 링크. 동기 호출, 연결마다 직렬 background queue 사용. 서명은 지연될 수 있다. Swift에서 캡처 없는 IBEmit과 유효한 ctx를 사용하고 콜백 내 재진입/throw 금지. 입력 포인터는 호출 내내 유효하고 변경 불가, 콜백 출력은 반환 전 Data로 복사. 성공 0이면 콜백 한 번, 오류면 없음. 출력 wire는 호출 순서대로 모두 외부 전송하고 plain만 앱으로 전달. TLS 레코드와 앱 메시지 경계는 무관. 네트워크, QR 파싱, 타임아웃, 재연결은 호출자 책임.

- ib_open: 유효한 borrowed Secure Enclave P256 private SecKeyRef (호출자가 leaf와 일치 및 접근 권한 보장, 내부 retain), 클라이언트 leaf DER 1..65535 bytes 하나, 신뢰한 QR의 서버 leaf 전체 DER SHA256 raw 32 bytes, SNI용 이름 1..253 bytes (NUL 제외). 반환 id와 ClientHello 보관. id는 프로세스 내 단조증가 값이며 포인터나 접근 권한이 아님. 외부에 노출하지 말 것.
- ib_receive: 순서대로 암호문 1..65536 bytes. 상태 0 협상, 1 ready, 2 peer 종료(close만 허용). transport EOF만으로 정상 종료로 보지 말 것.
- ib_write: ready에서만 평문 1..16384 bytes. 큰 데이터는 분할.
- ib_close: 취소/오류/종료 시 살아 있는 id마다 한 번 호출. 상태 3과 남은 wire(가능하면 전송), id 폐기. 중복 close 불가. close 누락 시 자원 유지.
- -1 입력/키 거부, -2 없는 id 또는 peer 종료, -3 사용 중(직렬화 후 재시도), -4 TLS/생성 실패(id 폐기, 전송 중단), -5 협상 중 write, -6 내부 panic(해당 세션 재사용 금지, 자원 회수 미보장). 잘못된 포인터/CF 객체는 보호 불가.

## 연결별 신뢰 정책

- `ib_open`마다 독립된 TLS 1.3 설정, 클라이언트 인증서와 서명 완료 플래그를 만든다. 호출자가 해당 연결에 사용할 키를 명시하며 자동 검색, 키 생성, 전역 기본 키 또는 소프트웨어 키 대체는 없다. 매번 새 키를 발급한다는 뜻은 아니다. 키와 leaf 공개키의 일치 확인은 호출자 책임이다. 개인키는 내보내지 않으며 `SecKey` 참조를 연결 종료 시 해제한다. ECDSA P-256/SHA-256만 지원한다. 서명 실패 또는 서명 없이 협상이 완료되면 연결을 폐기한다. ready는 상대의 클라이언트 승인까지 보장하지 않는다.
- 서버 신원은 신뢰한 QR의 전체 leaf DER SHA-256 핀으로 고정한다. 변경 시 별도 신뢰 경로에서 다시 등록해야 한다. 호스트는 SNI용이며 CA 체인, SAN, 폐기 여부는 검사하지 않는다. 일반 웹 PKI 대체용이 아니다. TLS 1.3 CertificateVerify와 Finished 검증은 rustls/ring에 맡기며 세션을 재개하지 않는다.
- 클라이언트는 open 시, 서버는 핀 대조 후 협상 시 X.509 v3 leaf 구조와 `notBefore ≤ 현재 UTC ≤ notAfter`를 확인한다. DER UTCTime/GeneralizedTime을 초 단위로 읽으며 파싱 실패, 역전, 미도래, 만료 시 거부한다. 신뢰할 수 있는 시스템 시계가 필요하다. 연결 중 주기적 재검사는 하지 않는다.

## 오프라인 검증

Apple Silicon Mac, Xcode iPhoneOS SDK, Rust 1.90.0 및 aarch64-apple-ios 표준 라이브러리, Cargo.lock의 호스트와 대상 의존성 캐시가 필요하다. 이 폴더에서 `sh verify.sh` 실행. 호스트 단위 테스트, 고정 의존성 release 빌드, Swift 헤더 타입 검사와 검증용 dylib 링크 후 arm64, iOS 15.0 최소 버전, 공개 함수 5개, 서명 부재를 확인한다. 제품 라이브러리는 `target/aarch64-apple-ios/release/libios_byte_bridge.a`. Runner와 독립적이며 실기기 키나 네트워크를 사용하지 않는다.

## Runner 연결 상태

Runner는 iphoneos 빌드에서 `build-runner.sh`로 정적 라이브러리를 생성하고 링크한다. Xcode 빌드 환경에도 Rust 도구와 오프라인 캐시가 필요하다. 시뮬레이터는 지원하지 않는다. `AppDelegate`가 엔진별 `net.tinyrack.unum/connect_tls`를 등록한다. `open`의 계약에 DNS 이름이 없어 고정 SNI `connect.invalid`를 사용한다. 서버의 SNI 라우팅 호환성은 미검증이다.

`ConnectVault.shared`는 기기용 Runner에만 주입한다. `ConnectIdentity`는 별도 의존성이며 미주입 시 open은 실패한다. 앱 전용 접근 그룹과 전용 서비스, WhenUnlockedThisDeviceOnly, 동기화 및 인증 UI 금지를 적용한다. 그룹이 유효하지 않거나 읽을 수 없으면 대체 저장하지 않는다. 서버 UUID와 핀별 항목 안에서 세션·계정·클라이언트 인증서 SHA-256을 구분하며, 동일한 인수 완료 등록의 재시도는 원본을 삭제하지 않는다. 로컬 철회는 대상의 기존 연결에서 늦게 도착한 등록도 차단한다. 재시작 시 남은 임시 기록은 해당 범위의 다음 접근에서 정리한다. 인수 저장과 Flutter 응답은 단일 트랜잭션이 아니므로 그 사이 프로세스가 종료되면 인수 기록이 남을 수 있다. Flutter에는 저장 후 재구성한 `stored:true`와 두 ID만 전달한다. 같은 채널과 연결의 `acceptStored`에서 두 ID가 일치할 때만 인수한다. 인수 전 종료·실패·엔진 분리는 해당 영수증만 폐기한다.

Flutter 소스 체크아웃을 `FLUTTER_ROOT`로 지정하고 `sh verify-runner.sh` 실행. 로컬 엔진 헤더와 등록기 선언 대역을 사용한 Runner Swift 오브젝트 컴파일 및 별도 호스트 모의 검사다. 실제 Flutter 엔진 링크, 앱 실행 또는 보호 저장 검증을 대신하지 않는다.

## 후보 등록과 발급

`CARGO_HOME="$PWD/target/cargo-home" cargo fetch --locked --target aarch64-apple-ios --target aarch64-apple-darwin`으로 프로젝트 캐시를 준비한다. `sh cert/check.sh`는 임시 정수 핸들만 사용한다. `ib_issue`는 borrowed enclave SecKey와 공개점만 받는다. rcgen 0.14.12의 PublicKeyData/SigningKey가 인증서와 서명 입력을 만들며 기존 probe_sign과 ring 검증을 거쳐 365일 clientAuth leaf를 반환한다. 모의 검사는 유효 서명이나 기기 동작을 증명하지 않는다.

등록용 `open`은 `create:true`만 지원한다. 매 연결마다 서버·핀·새 로컬 UUID로 키를 분리한다. 세션·계정 영수증 인수 중 Vault의 device(leaf SHA-256)를 인덱스로 UUID와 원본 DER를 별도 보호 항목에 추가한다. 인수 전 실패 시 해당 후보만 폐기한다. 두 항목은 단일 트랜잭션이 아니며 비정상 종료·잠금 시 잔여 항목이 생길 수 있다. 철회 후 잔여 키/leaf 정리와 갱신은 미구현이다.

## 기존 세션 활성화

같은 `connect_tls`의 별도 메서드 `openSession`은 `serverId`, `serverCertSha256`, `accountId`, `sessionId`만 받는다. 인수된 Vault 항목의 leaf 해시, 원본 DER, 범위별 키 태그와 공개키를 확인한다. 누락·불일치 시 등록 또는 키 생성으로 전환하지 않는다. 반환값은 `id`, 공개 leaf DER `certificate`, `ready:false`, `outbound`, 빈 `plaintext`다. 승인 전 `receive`와 `close`만 허용한다.

첫 mTLS ready에서 등록을 다시 확인하고 UCA1 116바이트를 같은 TLS에 한 번 기록한다. `outbound`에는 Finished 이후 암호문이 이어진다. 이때도 Flutter `ready`는 false다. 같은 TLS 안에서 정확히 4바이트를 모아 `UCO1`만 성공으로 처리한다. `UCR1`은 명시적 거절(`connect_session_rejected`), `UCE1`은 일시 오류(`connect_session_unavailable`)다. 선행 데이터·거절/오류 뒤 추가 데이터·미지 응답과 TLS 종료는 실패다. 응답 평문을 전달하거나 오류로 저장된 등록을 삭제하지 않는다. 로컬 철회는 다음 처리 시 검사한다. 전송 실패·EOF 시 호출자가 `close`해야 한다.

`UCO1` 이후 `write`는 1..16384바이트다. 승인과 함께 수신한 첫 조각부터 앱 바이트만 `plaintext`로 전달한다. 네이티브는 9바이트 헤더(kind 1..8, 0이 아닌 채널 ID, 길이 0..65536, finish/cancel 길이 0)로 경계를 추적해 중복 승인을 거부한다. 본문은 검사하지 않으며 전체 프레임 해석은 Dart가 담당한다.
