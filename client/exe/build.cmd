@echo off
rem Build TempAdmin.exe with the C# compiler bundled in Windows (.NET Framework 4.x). No extra install needed.
setlocal
cd /d "%~dp0"
set CSC=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe
if not exist "%CSC%" set CSC=%WINDIR%\Microsoft.NET\Framework\v4.0.30319\csc.exe
"%CSC%" /nologo /target:winexe /optimize+ /codepage:65001 /out:TempAdmin.exe /win32manifest:app.manifest ^
  /r:System.dll /r:System.Drawing.dll /r:System.Windows.Forms.dll TempAdmin.cs
if errorlevel 1 (
  echo BUILD FAILED
  exit /b 1
)
echo Built TempAdmin.exe
endlocal
