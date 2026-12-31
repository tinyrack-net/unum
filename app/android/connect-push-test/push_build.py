"""Offline Windows build only. No Flutter invocation, adb, device or user signer."""
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import zipfile

HERE = Path(__file__).resolve().parent
SDK = Path(os.environ['ANDROID_HOME'])
TOOLS = SDK / 'build-tools/36.0.0'
ANDROID = SDK / 'platforms/android-36/android.jar'
CACHE = Path(os.environ.get('GRADLE_USER_HOME', Path.home() / '.gradle'))
MODULES = CACHE / 'caches/modules-2/files-2.1'


def run(*args, **kwargs):
    subprocess.run(args, check=True, timeout=180, **kwargs)


def build(tmp, dest, package):
    lib, = CACHE.glob('wrapper/dists/gradle-9.5.0-all/*/gradle-9.5.0/lib')
    stdlib, = MODULES.glob('org.jetbrains.kotlin/kotlin-stdlib/2.2.10/*/*.jar')
    annotations, = MODULES.glob('org.jspecify/jspecify/1.0.0/*/*.jar')
    lifecycle, = MODULES.glob('androidx.lifecycle/lifecycle-common/2.7.0/*/*.jar')
    webkit, = MODULES.glob('androidx.webkit/webkit/1.14.0/*/*.aar')
    engine = Path(shutil.which('flutter')).parent / 'cache/artifacts/engine/android-x64/flutter.jar'
    with zipfile.ZipFile(webkit) as aar:
        web = Path(aar.extract('classes.jar', tmp))
    src = HERE.parent / 'app/src'
    files = [file for flavor in ('main', 'noPush', 'play')
             for file in (src / flavor / 'kotlin/net/tinyrack/unum').glob('*.kt')]
    # The default noPush bridge keeps Android session-store removal offline.
    # Exercise the real fcm delivery layer directly, not the SDK entry points.
    nimbus, = MODULES.glob('com.nimbusds/nimbus-jose-jwt/10.6/*/*.jar')
    java = src / 'fcm/java/net/tinyrack/unum/push'
    ingress = tmp / 'ingress.jar'
    classes = tmp / 'java'
    classes.mkdir()
    run('javac', '--release', '17', '-proc:none', '-classpath', os.pathsep.join(map(str, [ANDROID, nimbus])),
        '-d', classes, *(java / (name + '.java') for name in
                         ('FcmIngress', 'FcmJweVerifier', 'FcmReplay', 'AndroidFcmReplay')))
    run('jar', 'cf', ingress, '-C', classes, '.')
    files.extend((src / 'fcm/kotlin/net/tinyrack/unum/push').glob('Push*.kt'))
    files.append(HERE / 'PushProbe.kt')
    jar = tmp / 'test.jar'
    deps = [ANDROID, stdlib, lifecycle, web, engine, annotations, ingress, nimbus]
    run('java', '-cp', str(lib / '*'), 'org.jetbrains.kotlin.cli.jvm.K2JVMCompiler',
        '-language-version', '2.2', '-no-stdlib', '-no-reflect', '-no-jdk', '-jvm-target', '17', '-classpath',
        os.pathsep.join(map(str, deps)), '-d', jar, *files)
    run('java', '-cp', TOOLS / 'lib/d8.jar', 'com.android.tools.r8.D8', '--min-api', '29',
        '--lib', ANDROID, '--classpath', engine, '--classpath', lifecycle, '--classpath', web,
        '--output', tmp, jar, stdlib, ingress, nimbus)
    manifest = tmp / 'AndroidManifest.xml'
    manifest.write_text(f'''<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="{package}">
    <uses-sdk android:minSdkVersion="29" android:targetSdkVersion="36"/>
    <application android:testOnly="true" android:allowBackup="false" android:hasCode="true"/>
    <instrumentation android:name="net.tinyrack.unum.push.PushProbe" android:targetPackage="{package}"/>
</manifest>''', encoding='utf-8')
    raw = tmp / 'raw.apk'
    run(TOOLS / 'aapt2.exe', 'link', '-I', ANDROID, '--manifest', manifest, '-o', raw)
    with zipfile.ZipFile(raw, 'a') as apk:
        apk.write(tmp / 'classes.dex', 'classes.dex')
    aligned = tmp / 'aligned.apk'
    run(TOOLS / 'zipalign.exe', '4', raw, aligned)
    key = tmp / 'fixture.p12'
    env = dict(os.environ, PROBE_PASS=secrets.token_hex(24))
    run('keytool', '-genkeypair', '-alias', 'fixture', '-storetype', 'PKCS12', '-keystore', key,
        '-keyalg', 'EC', '-groupname', 'secp256r1', '-validity', '2', '-dname', 'CN=Temporary Probe',
        '-storepass:env', 'PROBE_PASS', env=env)
    signer = ['java', '-jar', TOOLS / 'lib/apksigner.jar']
    run(*signer, 'sign', '--ks', key, '--ks-pass', 'env:PROBE_PASS', '--v4-signing-enabled', 'false',
        '--out', dest, aligned, env=env)
    run(*signer, 'verify', dest)
    report = subprocess.check_output([TOOLS / 'aapt2.exe', 'dump', 'permissions', dest], text=True)
    if report.strip() != 'package: ' + package:
        raise RuntimeError('Expected a permissionless APK')
