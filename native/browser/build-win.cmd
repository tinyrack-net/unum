@echo off
setlocal
call "%~1\VC\Auxiliary\Build\vcvarsall.bat" %~2 || exit /b 1
cl /nologo /std:c++20 /MT /O2 /LD /DNDEBUG /DUNICODE /D_UNICODE /DNOMINMAX ^
  /DWIN32_LEAN_AND_MEAN /D_HAS_EXCEPTIONS=0 /DCEF_USE_BOOTSTRAP ^
  /DCEF_API_VERSION=CEF_API_VERSION_LAST /I. "%~dp0host-win.cc" ^
  /link /out:unum_browser.dll /DELAYLOAD:libcef.dll ^
  b\libcef_dll_wrapper\Release\libcef_dll_wrapper.lib Release\libcef.lib ^
  comctl32.lib crypt32.lib delayimp.lib gdi32.lib rpcrt4.lib shlwapi.lib ^
  wintrust.lib ws2_32.lib user32.lib advapi32.lib ole32.lib shell32.lib
exit /b %errorlevel%
