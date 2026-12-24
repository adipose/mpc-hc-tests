@echo off
rem Static CRT and subsystem 6.01 so the tools also run on Windows 7 SP1. MH defaults to the minhook sources of the
rem mpc-hc checkout this repo is mounted in as tests\.
setlocal
cd /d %~dp0
if not defined MH set MH=%~dp0..\..\..\src\thirdparty\minhook\minhook
if not exist "%MH%\include\MinHook.h" echo MinHook.h not found, set MH to the minhook folder& exit /b 1
for /f "usebackq delims=" %%i in (`"%ProgramFiles(x86)%\Microsoft Visual Studio\Installer\vswhere.exe" -latest -property installationPath`) do set VS=%%i
call "%VS%\VC\Auxiliary\Build\vcvars64.bat" >nul
if not exist obj mkdir obj
cl /nologo /O2 /MT /LD /EHsc /Foobj\ /I"%MH%\include" dllswap.cpp "%MH%\src\buffer.c" "%MH%\src\hook.c" "%MH%\src\trampoline.c" "%MH%\src\hde\hde64.c" /Fe:dllswap.dll /link /NOLOGO /SUBSYSTEM:WINDOWS,6.01 || exit /b 1
cl /nologo /O2 /MT /EHsc /Foobj\ htrun.cpp /Fe:htrun.exe /link /NOLOGO /SUBSYSTEM:CONSOLE,6.01 || exit /b 1
cl /nologo /O2 /MT /EHsc /Foobj\ mkwmv3.cpp /Fe:mkwmv3.exe /link /NOLOGO /SUBSYSTEM:CONSOLE || exit /b 1
