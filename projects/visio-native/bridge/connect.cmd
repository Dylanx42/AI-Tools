@echo off
setlocal
if "%~1"=="" (
  echo Usage: connect.cmd FULL_PATH_TO_SESSION_TICKET 1>&2
  exit /b 2
)
if not defined VISIO_BRIDGE_BASE set "VISIO_BRIDGE_BASE=%LOCALAPPDATA%\VisioBridge"
set "base=%VISIO_BRIDGE_BASE%"
set "ver=1.0.0-preview.60663490"
if not defined VISIO_BRIDGE_DOTNET set "VISIO_BRIDGE_DOTNET=%base%\sdk-10.0.404\dotnet.exe"
if not defined VISIO_BRIDGE_PEER set "VISIO_BRIDGE_PEER=%base%\peer\VisioPeer.dll"
if not defined VISIO_BRIDGE_MCP set "VISIO_BRIDGE_MCP=%base%\tool\.store\microsoft.visio.mcp\%ver%\microsoft.visio.mcp\%ver%\tools\net10.0\any\VisioMCPServer.dll"
if not exist "%~1" (echo Start the Mac MCP relay first. 1>&2 & exit /b 2)
if not exist "%VISIO_BRIDGE_DOTNET%" (echo Set VISIO_BRIDGE_DOTNET to dotnet.exe. 1>&2 & exit /b 2)
if not exist "%VISIO_BRIDGE_PEER%" (echo Set VISIO_BRIDGE_PEER to VisioPeer.dll. 1>&2 & exit /b 2)
if not exist "%VISIO_BRIDGE_MCP%" (echo Set VISIO_BRIDGE_MCP to the installed Microsoft Visio MCP DLL. 1>&2 & exit /b 2)
"%VISIO_BRIDGE_DOTNET%" "%VISIO_BRIDGE_PEER%" "%~f1" "%VISIO_BRIDGE_MCP%"
exit /b %ERRORLEVEL%
