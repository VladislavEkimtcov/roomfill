@echo off
rem Builds heights.exe (the heights spike) with VS 2022 Build Tools (x64). Not part of the release.
setlocal
cd /d "%~dp0"
set "VSWHERE=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
for /f "usebackq delims=" %%i in (`"%VSWHERE%" -latest -products * -property installationPath`) do set "VSDIR=%%i"
call "%VSDIR%\VC\Auxiliary\Build\vcvars64.bat" >nul || exit /b 1
cl /nologo /O2 /W3 /EHsc /std:c++17 /MT /D_CRT_SECURE_NO_WARNINGS heights.cpp /link ole32.lib || exit /b 1
