---
name: live-model-testing
description: Run an explicitly approved live LLM diagnostic, never CI or ordinary tests.
---

* When explicitly authorized by the user, you may run isolated manual
  live LLM checks. Use only
  Bifrost at `https://llm.winetree94.com/v1` with model
  `opencode-go/deepseek-v4.1-flash`. Launch the manual check from the user's
  interactive login shell (`zsh -lic` in WSL, not just `zsh -lc`). The calling process
  must read `BIFROST_DEV_API_KEY` directly from its environment. If unavailable,
  stop; never substitute another credential, provider or model. Use synthetic
  inputs only. Never send private conversations, project data or real tool
  results. Never print, log, persist or put credentials in command arguments.
