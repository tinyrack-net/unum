import 'dart:convert';

import '../core_client.dart';

final architectureBytes = utf8.encode(_html);
final architectureAttachment = ChatAttachment(
  'architecture',
  'architecture.html',
  'text/html',
  architectureBytes.length,
  null,
  null,
);

const _html = r'''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Unum · Request flow</title>
<style>
  :root {
    color-scheme: light dark;
    --paper: #f5f7fb; --card: #fff; --ink: #18243a; --muted: #51627a;
    --line: #d8dfeb; --blue: #2254bc; --violet: #7041bf; --green: #007463;
  }
  @media (prefers-color-scheme: dark) {
    :root {
      --paper: #101520; --card: #1b2333; --ink: #eff4ff; --muted: #afbdd3;
      --line: #334158; --blue: #8fbaff; --violet: #c0a4ff; --green: #61d7c1;
    }
  }
  * { box-sizing: border-box }
  body { margin: 0; color: var(--ink); background: var(--paper); font: 14px/1.45 system-ui, sans-serif }
  main { max-width: 900px; margin: auto; padding: clamp(12px, 3vw, 26px) }
  header { display: flex; align-items: center; gap: 10px; margin-bottom: 14px }
  header span { color: var(--blue); font: bold 11px monospace; letter-spacing: .12em }
  h1 { margin: 0; font-size: 18px; letter-spacing: -.03em; border-left: 1px solid var(--line); padding-left: 10px }
  ol { list-style: none; margin: 0; padding: 0; display: grid; gap: 32px; grid-template-columns: repeat(3, 1fr) }
  li {
    position: relative; background: var(--card); padding: 14px; border-radius: 14px;
    border: 1px solid var(--line); box-shadow: 0 3px 8px #12204308;
    display: grid; gap: 8px; --accent: var(--blue);
  }
  li:nth-child(2) { --accent: var(--violet) }
  li:last-child { --accent: var(--green) }
  svg {
    width: 36px; height: 36px; padding: 7px; color: var(--accent); border-radius: 10px;
    background: color-mix(in srgb, currentColor 12%, transparent);
    fill: none; stroke: currentColor; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round;
  }
  b { display: block; font-size: 15px }
  small { color: var(--muted); font-size: 13px }
  li:not(:last-child)::after {
    content: ''; position: absolute; width: 18px; height: 12px; background: var(--muted);
    left: calc(100% + 17px); top: 50%; transform: translate(-50%, -50%);
    clip-path: polygon(0 42%, 78% 42%, 55% 10%, 64% 0, 100% 50%, 64% 100%, 55% 90%, 78% 58%, 0 58%);
  }
  details { margin-top: 14px; border-top: 1px solid var(--line) }
  summary { cursor: pointer; color: var(--blue); font-weight: 600; padding: 12px 0 4px }
  p { margin: 4px 0 0; color: var(--muted) }
  @media (max-width: 579px) {
    ol { grid-template-columns: 1fr; gap: 24px }
    li { grid-template-columns: auto 1fr; align-items: center; padding: 10px; gap: 12px }
    li:not(:last-child)::after {
      left: 28px; top: calc(100% + 13px); transform: translate(-50%, -50%) rotate(90deg);
    }
  }
</style>
</head>
<body>
<main>
  <header><span>UNUM</span><h1>Request flow</h1></header>
  <ol>
    <li>
      <svg aria-hidden="true" viewBox="0 0 24 24"><rect x="2" y="3" width="20" height="15" rx="3"/><path d="M12 18v3m-5 0h10M6 8h8m-8 4h5"/></svg>
      <div><b>Client</b><small>Send a request</small></div>
    </li>
    <li>
      <svg aria-hidden="true" viewBox="0 0 24 24"><rect x="3" y="3" width="18" height="7" rx="2"/><rect x="3" y="14" width="18" height="7" rx="2"/><path d="M7 6.5h1M7 17.5h1"/></svg>
      <div><b>Server</b><small>Authorize the call</small></div>
    </li>
    <li>
      <svg aria-hidden="true" viewBox="0 0 24 24"><rect x="2" y="4" width="20" height="16" rx="3"/><path d="m6 9 3 3-3 3m6 0h5"/></svg>
      <div><b>Environment</b><small>Run the command</small></div>
    </li>
  </ol>
  <details>
    <summary>How does the result get back?</summary>
    <p>The environment’s envd sends the output over its existing connection to the server. The server relays the result to the client.</p>
  </details>
</main>
</body>
</html>''';
