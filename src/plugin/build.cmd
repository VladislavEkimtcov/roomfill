@echo off
rem Build Roomfill.dll and test_host.exe with VS 2022 Build Tools (x64).
setlocal
cd /d "%~dp0"
call "C:\Program Files (x86)\Microsoft Visual Studio\2022\BuildTools\VC\Auxiliary\Build\vcvars64.bat" >nul || exit /b 1
if not exist build mkdir build
set FLAGS=/nologo /O2 /Brepro /fp:precise /EHsc /std:c++17 /W3 /MT /DNDEBUG /D_CRT_SECURE_NO_WARNINGS
cl %FLAGS% /LD roomfill.cpp /Fobuild\ /Febuild\Roomfill.dll /link /Brepro advapi32.lib || exit /b 1
cl %FLAGS% test_host.cpp /Fobuild\ /Febuild\test_host.exe /link /Brepro advapi32.lib || exit /b 1
echo BUILD OK
