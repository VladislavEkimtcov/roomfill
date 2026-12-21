@echo off
rem Build Roomfill.dll and test_host.exe with VS 2022 Build Tools (x64).
setlocal
cd /d "%~dp0"
set "VSWHERE=%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe"
for /f "usebackq delims=" %%i in (`"%VSWHERE%" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath`) do set "VSDIR=%%i"
if not defined VSDIR (echo Visual Studio C++ build tools not found & exit /b 1)
call "%VSDIR%\VC\Auxiliary\Build\vcvars64.bat" >nul || exit /b 1
if not exist build mkdir build
set FLAGS=/nologo /O2 /Brepro /fp:precise /EHsc /std:c++17 /W3 /MT /DNDEBUG /D_CRT_SECURE_NO_WARNINGS
cl %FLAGS% /LD roomfill.cpp /Fobuild\ /Febuild\Roomfill.dll /link /Brepro advapi32.lib || exit /b 1
cl %FLAGS% test_host.cpp /Fobuild\ /Febuild\test_host.exe /link /Brepro advapi32.lib || exit /b 1
echo BUILD OK
