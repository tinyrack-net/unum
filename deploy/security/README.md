# Chromium seccomp profile

`seccomp.json` is an unmodified copy of `/usr/share/containers/seccomp.json`
from the `golang-github-containers-common` package, version `0.66.0+ds2-3`
([upstream](https://github.com/containers/common/tree/v0.66.0/pkg/seccomp)).
SHA-256: `886ae167646b7e5db381ecf7c31e6de720a8e8da15cf3202fe1f67f424af2b75`.

Copyright 2018, github.com/containers/common authors.
Seccomp sources: Copyright 2013–2021, Docker, Inc.
Licensed under the [Apache License, Version 2.0](LICENSE).

Use this profile only for the isolated non-root browser. It allows Chromium to
create user namespaces while retaining the containers-common syscall filter.
When updating, review syscall and capability changes, verify the package and
license, then update the checksum here and in `scripts/test_browser_compose.py`.
