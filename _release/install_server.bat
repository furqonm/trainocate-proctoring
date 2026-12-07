@echo off
setlocal EnableExtensions EnableDelayedExpansion

set "SELF_PATH=%~f0"
set "RELEASE_DIR=%~dp0"
if "%RELEASE_DIR:~-1%"=="\" set "RELEASE_DIR=%RELEASE_DIR:~0,-1%"
for %%I in ("%RELEASE_DIR%\..") do set "PARENT_DIR=%%~fI"

set "NON_INTERACTIVE=0"
set "AUTO_START=0"
set "REBUILD_CLIENT=0"
set "SERVER_PORT=8000"
set "ADMIN_TOKEN=admin-dev"
set "CLIENT_URL="
set "TARGET_DIR="

:parse_args
if "%~1"=="" goto args_done
if /i "%~1"=="--non-interactive" set "NON_INTERACTIVE=1"
if /i "%~1"=="-y" set "NON_INTERACTIVE=1"
if /i "%~1"=="--start" set "AUTO_START=1"
if /i "%~1"=="--rebuild-client" set "REBUILD_CLIENT=1"
if /i "%~1"=="--port" (
    set "SERVER_PORT=%~2"
    shift
)
if /i "%~1"=="--token" (
    set "ADMIN_TOKEN=%~2"
    shift
)
if /i "%~1"=="--client-url" (
    set "CLIENT_URL=%~2"
    shift
)
if /i "%~1"=="--dir" (
    set "TARGET_DIR=%~2"
    shift
)
shift
goto parse_args
:args_done

:: Use repo server\ if running inside repo _release\, otherwise extract standalone into .\server\
if defined TARGET_DIR (
    set "SERVER_DIR=%TARGET_DIR%"
    set "PROJECT_ROOT=%RELEASE_DIR%"
) else if exist "%PARENT_DIR%\server\main.py" (
    set "SERVER_DIR=%PARENT_DIR%\server"
    set "PROJECT_ROOT=%PARENT_DIR%"
) else (
    set "SERVER_DIR=%RELEASE_DIR%\server"
    set "PROJECT_ROOT=%RELEASE_DIR%"
)

echo ============================================================
echo   Trainocate SecureExam Proctor - Windows Portable Installer
echo ============================================================
echo   Installer   : %SELF_PATH%
echo   Server Dir  : %SERVER_DIR%
echo.

if not exist "%SERVER_DIR%\main.py" (
    echo [..] Extracting embedded server package to "%SERVER_DIR%" ...
    if not exist "%SERVER_DIR%" mkdir "%SERVER_DIR%"
    powershell -NoProfile -ExecutionPolicy Bypass -Command "$lines = Get-Content -LiteralPath '%SELF_PATH%'; $s = [Array]::IndexOf($lines, ':: __PAYLOAD_ZIP_START__') + 1; $e = [Array]::IndexOf($lines, ':: __PAYLOAD_ZIP_END__') - 1; $b64 = ($lines[$s..$e] | ForEach-Object { $_.Substring(3) }) -join ''; $zip = Join-Path $env:TEMP ('tp_srv_' + [guid]::NewGuid().ToString('N') + '.zip'); [IO.File]::WriteAllBytes($zip, [Convert]::FromBase64String($b64)); Expand-Archive -Path $zip -DestinationPath '%SERVER_DIR%' -Force; Remove-Item $zip -Force"
    if not exist "%SERVER_DIR%\main.py" (
        echo [ERROR] Failed to extract embedded server files.
        goto fail
    )
    echo [OK] Server source extracted.
)

cd /d "%SERVER_DIR%"

:: 1. Locate Python 3.10+
set "PYTHON_CMD="
where py >nul 2>&1
if %errorlevel%==0 (
    py -3 -c "import sys; assert sys.version_info >= (3, 10)" >nul 2>&1
    if !errorlevel!==0 set "PYTHON_CMD=py -3"
)
if not defined PYTHON_CMD (
    where python >nul 2>&1
    if !errorlevel!==0 (
        python -c "import sys; assert sys.version_info >= (3, 10)" >nul 2>&1
        if !errorlevel!==0 set "PYTHON_CMD=python"
    )
)
if not defined PYTHON_CMD (
    echo [ERROR] Python 3.10 or newer is required but was not found on PATH.
    echo         Install via winget: winget install Python.Python.3.12
    echo         Or download: https://www.python.org/downloads/windows/
    goto fail
)

for /f "delims=" %%V in ('%PYTHON_CMD% -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}')"') do set "PY_VER=%%V"
echo [OK] Found Python %PY_VER% [%PYTHON_CMD%]

:: 2. Create virtual environment if missing
if not exist ".venv\Scripts\python.exe" (
    echo [..] Creating virtual environment in .venv ...
    %PYTHON_CMD% -m venv .venv
    if errorlevel 1 (
        echo [ERROR] Failed to create virtual environment.
        goto fail
    )
) else (
    echo [OK] Existing virtual environment found in .venv
)

:: 3. Install Python dependencies
echo [..] Installing server dependencies [FastAPI, Uvicorn, Ultralytics, OpenCV, httpx]...
".venv\Scripts\python.exe" -m pip install --upgrade pip
if errorlevel 1 (
    echo [WARN] pip upgrade failed; continuing with existing pip...
)
".venv\Scripts\python.exe" -m pip install -r requirements.txt httpx
if errorlevel 1 (
    echo [ERROR] Failed to install Python dependencies from requirements.txt.
    goto fail
)
echo [OK] Python dependencies installed.

:: 4. Prepare directories and YOLO11s model
if not exist "data" mkdir "data"
if not exist "evidence" mkdir "evidence"
if not exist "logs" mkdir "logs"
if not exist "models" mkdir "models"

if not exist "models\yolo11s.pt" (
    if exist "%PROJECT_ROOT%\..\AI-Proctoring\yolo11s.pt" (
        echo [..] Copying yolo11s.pt from sibling AI-Proctoring folder...
        copy /y "%PROJECT_ROOT%\..\AI-Proctoring\yolo11s.pt" "models\yolo11s.pt" >nul
    ) else (
        echo [..] Downloading yolo11s.pt ~18 MB for server-side photo verification...
        powershell -NoProfile -ExecutionPolicy Bypass -Command "try { Invoke-WebRequest -Uri 'https://github.com/ultralytics/assets/releases/download/v8.4.0/yolo11s.pt' -OutFile 'models\yolo11s.pt' -UseBasicParsing } catch { exit 1 }"
    )
    if exist "models\yolo11s.pt" (
        echo [OK] models\yolo11s.pt is ready.
    ) else (
        echo [WARN] Could not obtain models\yolo11s.pt. Server will still run; YOLO verification will show UNAVAILABLE.
    )
) else (
    echo [OK] models\yolo11s.pt already present.
)

:: 5. Run server verification tests
echo [..] Running server verification tests...
".venv\Scripts\python.exe" -m unittest discover -s tests
if errorlevel 1 (
    echo [ERROR] Server verification tests failed.
    goto fail
)
echo [OK] All server tests passed.

:: 6. Configure Windows Firewall for LAN access on TCP port
net session >nul 2>&1
if %errorlevel%==0 (
    echo [..] Configuring Windows Firewall rule for TCP port %SERVER_PORT%...
    netsh advfirewall firewall delete rule name="Trainocate Proctoring Server" >nul 2>&1
    netsh advfirewall firewall add rule name="Trainocate Proctoring Server" dir=in action=allow protocol=TCP localport=%SERVER_PORT% >nul
    if !errorlevel!==0 (
        echo [OK] Windows Firewall allows inbound TCP port %SERVER_PORT%.
    ) else (
        echo [WARN] Failed to add Windows Firewall rule automatically.
    )
) else (
    echo [INFO] Not running as Administrator; skipping automatic Firewall rule.
    echo        For LAN access from candidate laptops, run this in an Admin PowerShell:
    echo        netsh advfirewall firewall add rule name="Trainocate Proctoring Server" dir=in action=allow protocol=TCP localport=%SERVER_PORT%
)

:: 7. Generate start_server.bat convenience launcher
(
    echo @echo off
    echo cd /d "%%~dp0"
    echo if "%%PROCTOR_PORT%%"=="" set "PROCTOR_PORT=%SERVER_PORT%"
    echo if "%%PROCTOR_ADMIN_TOKEN%%"=="" set "PROCTOR_ADMIN_TOKEN=%ADMIN_TOKEN%"
    echo echo Starting Trainocate Proctoring Server on port %%PROCTOR_PORT%% ...
    echo echo Dashboard: http://localhost:%%PROCTOR_PORT%%/dashboard
    echo ".venv\Scripts\python.exe" main.py
) > "start_server.bat"
echo [OK] Created %SERVER_DIR%\start_server.bat

:: 8. Optional client LAN URL configuration & rebuild when running inside full repo
if exist "%PROJECT_ROOT%\package.json" (
    cd /d "%PROJECT_ROOT%"
    if defined CLIENT_URL (
        echo VITE_PROCTOR_SERVER_URL=%CLIENT_URL%> ".env"
        echo [OK] Updated .env with VITE_PROCTOR_SERVER_URL=%CLIENT_URL%
    ) else if not exist ".env" if exist ".env.example" (
        copy /y ".env.example" ".env" >nul
        echo [OK] Created .env from .env.example
    )

    if "%REBUILD_CLIENT%"=="1" goto do_rebuild_client
    if "%NON_INTERACTIVE%"=="0" (
        echo.
        choice /c YN /n /m "Rebuild client _release\SecureExam-Proctor.exe for a custom LAN server IP? [Y/N]: "
        if errorlevel 2 goto skip_client_rebuild
        if errorlevel 1 (
            set /p "INPUT_URL=Enter Server URL [example http://192.168.1.10:%SERVER_PORT%]: "
            if not "!INPUT_URL!"=="" (
                echo VITE_PROCTOR_SERVER_URL=!INPUT_URL!> ".env"
                echo [OK] Updated .env to !INPUT_URL!
            )
            goto do_rebuild_client
        )
    )
)
goto skip_client_rebuild

:do_rebuild_client
where npm >nul 2>&1
if errorlevel 1 (
    echo [WARN] npm not found; skipping client rebuild.
    goto skip_client_rebuild
)
where cargo >nul 2>&1
if errorlevel 1 (
    echo [WARN] Rust cargo not found; skipping client rebuild.
    goto skip_client_rebuild
)
if not exist "node_modules" (
    echo [..] Installing frontend Node dependencies...
    call npm install
    if errorlevel 1 goto fail
)
echo [..] Building desktop client executable...
call npm run tauri build -- --no-bundle
if errorlevel 1 goto fail
copy /y "src-tauri\target\release\secure-exam-proctor.exe" "%RELEASE_DIR%\SecureExam-Proctor.exe" >nul
echo [OK] Updated %RELEASE_DIR%\SecureExam-Proctor.exe

:skip_client_rebuild

echo.
echo ============================================================
echo   Setup Complete
echo   Dashboard  : http://localhost:%SERVER_PORT%/dashboard
echo   AdminToken : %ADMIN_TOKEN% [set PROCTOR_ADMIN_TOKEN in prod]
echo   Start Cmd  : "%SERVER_DIR%\start_server.bat"
echo   LAN IPs    :
for /f "tokens=2 delims=:" %%A in ('ipconfig ^| findstr /i "IPv4"') do echo                http:%%A:%SERVER_PORT%
echo ============================================================
echo.

if "%AUTO_START%"=="1" (
    call "%SERVER_DIR%\start_server.bat"
    goto end
)

if "%NON_INTERACTIVE%"=="0" (
    choice /c YN /n /m "Start the proctoring server now? [Y/N]: "
    if errorlevel 2 goto end
    if errorlevel 1 call "%SERVER_DIR%\start_server.bat"
)

:end
exit /b 0

:fail
echo.
echo [FAILED] Setup did not complete.
if "%NON_INTERACTIVE%"=="0" pause
exit /b 1

:: __PAYLOAD_ZIP_START__
:: UEsDBBQAAAAIAFWwh13GeTjLIgsAAGkeAAAJAAAAY29uZmlnLnB53Vltc9pIEv7Or5hSqrbgDmMcx0nOW7kqGWRbawwsws56U3tT
:: gzSYMULi9ILDbuW/39MjCSQMSXav7ss5VWGY6enp7nn6ZRrDMG7CYKoe00jEiiUyWqaxSFgso5WM2DIK3SSMVPDI/HAufFb35IrJ
:: YKWiMFjIIGm0DMOo1dRiGUYJc8Pluhg/xWFQjMO4GEWyGCWzSAoPnGvTKFywpUhmvpqwfHWIr9lCsl7S8fm8GaybrKvcpFZ7xXoQ
:: CUJPQ9+DrD+wqfJl7cJ0LN61R+yDZlLnnKY5b7QiGYf+StYbraWIIHuta47NnHSz65gZnkiEUbPu7a7V71h7CORKeTJwpVHrDa6c
:: PQR++BgbNXPUubbv9zEQkTtTK+zvXvChOb7G8kYWLG+t3vImRu3nO8sZ24N+cVKZ9N+pjBMVBjhuaI7Gdscemv2xwzvO/V7OIkqU
:: q5YiSOKWG6+wazTojAcju3/FO4P+pX31dYG4q9HSots1as7YxJF7FIwTgXMAjJonpywWU8lLR/O5XNfL35V3zuIkarCjf9LneY3h
:: D8AaySSNAib0zcbrOJGLI2LGSpsZ3UWipgoQmIYRI9s3WXFFTSYCj+X21lgl1q4vRSA9CB3JVpxO6pHx6V/m0a/i6Pf20T/40W9G
:: kxkc/+1IycDfMBotyKiW9UZDM4syIQueRHLXv+kPPvYL/ctMIB4nrB/Un0C7a4BkBpVldFRW+ydn0O9BTyhPe6XIfGijYy7WBqHH
:: bGr88R030fiiL9ffJ3xhVe6p6L9WoGDGwEwSvNZ7Faj44fH3YKlBseEnQXAVwTlrt/Q/Jh4F0CGWSbiELAhwicDRrGf22VogwsRi
:: IdhExYKi4CydpAhN1wNnDJSEcetRJgh7dSP3F04rhJKcu9GoDQcjolVBUt9DT6tE/77dBrEWcRzOJcDtLVTA0iBJ58wT8WwSisiD
:: gBD+WcSsDh0SxXz5jKgMjmwFLSC2n9KnXDVqZvfW7vPx4Mbq7xe1REAS6AOPsNXQUtzLCDF0kirfA4YVwQnrapEujmGHiYjSzDzP
:: 4gnh2YOR50IVBqyNrJ/v7JHV5Z2ebfXH/N4aOQhV+wU5QJyZ8bU2IgSyg2nI0iclguxgT81VpBZsLgv5YvD1xYzZXVjDV17N+sW8
:: hYJDu4ODjaswfPQl6/hh6rEugjmzgkcVSEmIMErEDqj/yJB61RkedS3j/Fu7m1ty07SJ3nyk8OMy02ZhwMq7QfxlE7z5pd2zHD60
:: RpwEOAyU6gayzRnhRUvdvRuZes2xEKy7JP+bM/Y39raN6O84FMSvRmbXwvw7gBLGvEkDV7EnQGkCeybKE3NyxADWe2HXH8mwbByl
:: ks1EsBbsSc0FxIT2IE7EYqn8ObgU5td3VHOuBx+52Xc+QrMb64Gbl+OtjpfCjyVd6rWEi06kSM63lxh4McUv+P1Z/CODGWUUpjE0
:: itlExNKH0ZlYhQpkU+IDIWKknwDBgkw9U48z+DOs565r1xay34Vljrndx/n3Zq9kowOWfrlnY+3t0ti+tQZ34z/DLd9CzN6c5b7+
:: Yc8fu5ET9STIpEMYNHhEgML4Ao4Fo8/h7/t21RwLfmOPH7ge0F0b2cggaL5ixClG8GIzAiZxzy+q2PfRHPUBFdqYDw3a5ykxTxep
:: TyUVYuESXn5r/lJQO9v9dv9yQJvpU5+ZnZthxlMufCZh9YWKW0i+Wo9EUCimuAJ3AhCTVAQwS5k9GJ6SoZys8NSejwJTUlzUmMOs
:: StasvsGwK3CcLybS3656iPo5wOAy9xRkCrE3vv6KLCySzJFv73pje9iz4JgDfMChd8ybO3x/QK6LlHuQomP1enx4PegfZnIxGNwc
:: XPxo97vwpMtB587hPcouhyg3MndtZ9gzH5yDlAU2gW6kAHNsdQ+RvmIjnS5ZfQOCrLoxrF/GI5M7nZFlVZTPLy4/Cejv8vHd6Jsk
:: dm98mMR6sPgVEnLH+gobs9/lfTgbvzS/RucMLfOGsH2YYgxWX6PIclHp2JFpO1Ubkg/k7HAbCBF9qzM+SDKyvkWhw3yHLNDr7SP6
:: UutalyYAUMb1rvQHAw5yPQpl/Wi6ozDBHga9Ad505DWmfTTclPmN/aGHyClr25cP3OqbFxBxf6YvEVIYPDGIIX2ShyNlI7WHfnhy
:: EreWSea0+SOuIgWlpuwherwIPenHxyjnE5GinhczigqVqiiT7nbQtXrFG0Y/AA+JpykhHerWevntkh1l0HArJMJ4IzvAvr1yfgXv
:: t2/auojDMzaeQfisfvSk9qKKGsf5m2mJ6NUZdAYIUCKO8W6halmvZXVwXnbl53R6yOi8b95aukxpo9RA0KNnV5O9fY1vyYpGpxhl
:: RS19e4dvrvR9tpyFgcTMO1qfhOHc+FJmq596uqzOebdbZ2cZ33x0uhm9o9HpWcYLc+2cUxYPOdWW5sgyuS5NwA6Fx5muwGWg4vyB
:: osO5rq09NUnnWVrS945mQ4rLT8ISuGxCFh8/DLXq9XJobeZRtPkydDfLUbq5E7gOJ+FOGifhQv0uJrpu07VJF3hx6VmNpkJfJs9h
:: NGcXRUmy1zMKr3zxnD7X3YpPAFmTmhe/bUvOFRXeuM5zdpI7/0J85s8iCoCZGNPl9JhTzIoyiiOVwjOEz2MJCHlEf7gGerE7UQsZ
:: psnezTsVT76XKgK0UTbHLmjTWbtdLKMMp/bAswq88HmzWiy7ITwkfA6yhZP2dgWg56HrplFEPhBzPDlF6iegOj1AMVlz9IQkKDJD
:: vsy+r5vbhTznnpamdjJaeellOVBeLRcBb0vz5eT35sV8lvHK85U0d1besJvbyrtKCa0sVCmLne6y2uSr3CJfcpOqAA0avJW3wec7
:: rNpuvT2rskmK2BdXtwFnHl+LZ73p5H1zZ2WpEnfG0yWWj/Dua+9fJ7hoBq/L1ynXkj8idbkyk6i8Fi+lxMZIY4yiUNm0qE49HsAB
:: +FRAXRSAKtRkb15QRULFktNJ4XSKx06mRuUkWE/DXeBMN9lwwxu2zC2L15wAjIajKB1aIdMC7SM6qZo7nDzRYdtLq1o9zw4vdCrl
:: gzySb9d0ZsiiemkWmSWP/tu5PMeU5wu5iuq7hCG8ApJ6tf5uUPFS4+70ET0wd444uOkAt0Y9zNQbeccJMUAu+UJGj7JOD8HdENqk
:: PpE7253WzafqVNaGQqDDadSbbhFnGmi+WYFLPcN5k63wrsv4thTajHG9cb5RXk2ZijOfcWV91dTqNXRnsTSPY6jQqM8bOcGWQS7F
:: pzmF/7J62SROb2xoUXvIAzurKqwq7UcQ5eaDDPxFw7Z+0Dq6SSeo44R0hA6rV27645Eeq0St6G31w/ZVnvFkWgePPasE3YQsbseb
:: 9p2e3Vx3xZhBiAb/3r5zS36GDBXjl1usFf0PptytLZNovcNIPMOO1N9s+aHw4voBMQiYPJGfkzr8LCSMfjDSZHr03mg0Kgyr0AD7
:: vXdf0qF8+wc1aJKgJUh8diXq5PrAsaIoxO3dCz+Verxz0BKFZe2vWi2DT7rE7x9yD4L+nNMBBvfUmwOvZgaUJpqMiyXLy56sMZ+D
:: Lj+0Ar28aP4WnLK6gBz8AO43lDlaqw6Yb89Dyi7xp02R9lve+MnptaNvFpvspNFgf2cnm+3FjyetxTxvlWNT/IF6a/htgjDOw7n+
:: WgIrjPPhkF+Q+jxOp1P1uW7oBn0L9EZld+sZUVhmsNUUHuwd1zNVmhCffij58Brh6QWoK2wiufSRkg74RmMXXxn/HD0oCP5C+KG+
:: 4974kweaiUDCSMLvDzLfjwot8IvY+h2xRW/8vwCI1uR/hw/NvvYfUEsDBBQAAAAIAFWwh12LBj1EYgwAAJgvAAAFAAAAZGIucHnN
:: Wltz27gVftevQNkHky7DTbYvHbfalGsxiVpZ8kpyuhmPh8NQkI2YIrkEZcfx+r/34EYCIOX4ksmuJ5MhQPAA5/6dAzmOc4zzG7Ip
:: kzzJ0eKXCanxASoxxVWd+IhiStD2E0lyH61gAb7CeQ2vsyQ/P0+qJA8cxxkM1lWxQWmR1/hznZGPCOgVVa1mNkD7HFcDNUuv1OMn
:: WuTqmf6Wwd5/V8P6osLJiuTngvgqqXFNNliRVmMfsf+/FDkW68qkvtBOcAxD8aK+KYGYmg/zGx+NSFr7aFzjKqmLykcTQmE8K2tS
:: 5Ek2GLRcrMn5YBBnRXqJhu3JgvkEZlxvMFgcvouOQnjHpHE4j8JlhJbhz5MIjd+g6WyJol/Hi+UCTlfVJCUg7Joid4DgT5uKyQot
:: o1+X6Hg+PgrnH9B/ow8+X5QnwDl/xYhNTyYTNIrehCeTJdrbE0vw52QTp8Xqq+vy5GOGV2g8XUZvo3l34SuxLqnSC3J138KXA++f
:: 9zELtkNBkopROdzNZF1c4tw6/cl0/MtJ5O+UlFooVtA6qbfUeoOMvxcvUHi4HL+P0O9oNF4czqbT6HAZjWB4ODs6nkTieRnNj8bT
:: UAzm0SJaqg2qGq/ipO7bPktoHV9gWPIRwwqQzMRagfNV+7WYuk6qHGyJgu624Fq7pS2FhKsNyRNmojGYNNYo6a/AQsG1tJdpRjCT
:: W74utNnftpiy9TT+ZC5PcnqNq850hek2qzuLn20qPKwoQyEtIc1GUHiynI2nQOQomsqNbZMyhf11e5FC4burJYrRFDOWdmhafshC
:: D5jEptS+FMQa1dgWCq8rUt/0vUtSpoq+N11tspC0wnmKuZWJyRWuE5J1dIavxMqYhUZtnh1kfRP3+UwbNKY/hHs+9xp4Alc4jqaj
:: 8fQt95bpm/H8iDsIfBfr45Np+D4cT7iif0fRfD6b61taBxQ+jtxWm76tGY/ZD880gxVeo7y4jgktXA+9+Al8sjqQUqq3Vd5khgBW
:: uSo5BNs69QLwTzl2vQAIrItqk9R8ES1xOnQoBsmuqAMhffBvK3uxjWEqx2ktNlaJ41RmruBQvAUezg6UmnJICuq9+loklGD0c3wc
:: Lt8Bsxc4vYwpxPhY5JbhmySjMrUV23r46qXX0AsqYH4NtlJUNxrteXEtgkB1I/bmsYWAxtlH7RT7uyE4W/F5Pr2GoJFl2md8mzQr
:: KGa5jTNOclLHq4+C8SkI8KC1Q+AkXIbxaDwPNpcrUrngeMydh8tqC0zgz5BW4+KSDwUf/Fw8nfqaSBNqnZWfA3/G6bbGNK1IWbsi
:: 0XrNkhLCZkZBDrcgllOH5UnnDIFeEYzh1AYN1zmeh28hT9csBfJY6OoZ2XO8YI3r9ALE4Xp3zSZkjRwV4xwwvpoRFjubgjU3CyeQ
:: RWS4MxJ/OBqB+0xOjqYPCZ1Oyy19LrcqJd/HqZkTGn7po/htcr/Ga0+y0XjrFfLzN32YgIWRxyBFtzpoEOCp5lxn3PKbNww6nkLk
:: 8RmSPDszAxC8cyuPcVQhQjkvzGUQBqfmT7DfX9Gw5w8dC+Dd+1I4IseksW5PMQBqlwX3Aw53wTykWx6H8+X4cHwcTpeL+HDxnocb
:: zgfJa3FkiKknJdtSQX4InxVBsBi5l0VWbA6sNOozo/MbsOlx/C/1xxhl5wi4y1PXaxUnRfNSRg2GdIZydG8w8FFR4pxz56McX2ck
:: x0PHgaiSw/aAm4bOtl6/+McLSs4d/tW63ZQ7Bk65Y9CrgOlsDtEVV+7aM22qhOQ/RC4sDs5x7Tomz0AYKDngM6BxUkLu2JYlUPEM
:: GkoAZGXSljZbk3yLdxty5xNnPF1E8yWz25lVN1ga4dWB3xYAHnofTk6iBXJf+4j985DTJT+b8hQ+GR8uLYIeGs3QyfGIgTUAvpz8
:: EH9Osy2A18DarH3RTDl+Zze3ZOds5csjly1VfUFLzF7lmdQ9S6TMsv42RK90h+Sz0seBuu48FusHDE08wNMfmMDk/jyumGFrEU2g
:: 7ED76M18dmSq93/vonlkg9cheg1Gb2vek1GcAxoVxTKWbnWKImmz4vZ5zBTXVMSWHVarmCqDfTiqHEh4ydls4rNikgYdNkt7yjRd
:: J5yO4LMmqkMQQbP5COL6zx/06mwULQ7RZHw0hnrWQ+FC1GbyMBbJrgpKpYQdG1nhoSGnJ1XbCE5VWuBRicUkJtCz3algwVovO/NA
:: BiiXcSQxMxD9g0y51wT2LYXvsmnE1Sm08pch2uOV9h6fNSRvaexrGrciUMdtfFtjhgOlAMFrrERrNy+4XLWGhTbuUUCn+D5AphZk
:: fwcwPS6LFFL4OiuSuq865/RYi+n0DPizgPgTELWlOT3dtJ0bvSbj7Po2HpDq8zVd+FYnxNcF4Fts2cnJsZKXj/ZEw2ZPjXlKs1X8
:: gIM2VaPfytvnLchgtd2U1NVO6XWOqdmMlkrUth9vYr6r29rE908jlruJfprMHEImvQlD48O17PwP50Hr8EhGNEV3uFlEi8V4No05
:: eGElAXQlJgv4EjrAX3BOAVncCtgrjBboOaapshnVpGPPZndOGp1jN+HYym73jc1axRTM6J01NtZaavy1KoH8wZ03iN5DrysWrnk/
:: P41UGBErP8GM1U8RGzctLsWX3dbi0mj6WWyk+lf8qLzVIUgJfiWVpjnF3uldKUFPa0exCaMPJdgWdrktV3octkMw2t9fs0YGPWDm
:: aMVDCcblAssK+XCbX0IU4O0ZEKNYGFziG4BLQAv1m5KiLT/WCCcEarv3SbbFUVVBMl47I0IBCBTXkMLk0cElsu0mhwPfSgJ3jmrs
:: 8LKeiSP4VJAcPr+9vOMmz/HCJcML4oxP7qAATQnqGx9j6P6W7X23092kjIMrxhplsbNdY0JORfV7w00a6LHfhpSQBmTJAutUpgr0
:: XEUD5fDs2c5cVnKigRkR2Cd2NLDnhHewWc3XO5QVYD6cnUyX7r4nwqFsjGOpHxwYGtJZ5yhXOKuogvpQrobAJ9GbJfoPdNRt6AuF
:: YdnF5fQruFwB+h3IPLCQ2nMxM7M6IAl9LRaFrnBrfWAoxXptoKnvbJA7MplAucMGznRRLpuw7pD+xbzQRDo6gz1Q9gmCBLN8YFXc
:: Blho+4y/kPwS7oRV5ygrzoHwll0N8zRNgJkNNJRIneSrhIhrNF9eIUOPPinZlRXld89tH+n5SLYvyrXSFyWG317FDcHlwgnYZOS2
:: gQB6JrvrcFMfGqy0+igmZNxR5kVcHDvrPGjOr0Ta7iZAK6n/GSo+Ga/6sgk3b/vGrQvqulc/99VqJGe2JwUEiMYur8xup5nzWbOp
:: Tfi9UOuJ+V6Y+MOzvXYSvmCTVJfmCkcCgZj7Lk4fhwK2lR241ka9p65fBRZo+4e3/CB3UGyheltmmB9UIQGvE2VAzhCdKp5DwWqY
:: 7gwkJ1TK8R5JeW50W9slPJlyN5XmLbJlr0a/ZeErw4WUAQsW5s3okBWc+s0ls2Vh4JoBS2ihVZPi+J4MeKYl67hJbGx4d3sBUVdn
:: sAVjF4RDGGyWsmIJA+pssiG1Gv/48uW3yXRg8NppDGl9NQnqMQEH+xaK4XhDAyGANagJaQyE09O27sVBso8UdLIpDuD9T/C+QSJ8
:: RusVve7rVhuAUkpdCttuP/clXXbP86cU2zeU0OOl8iAownoR4oz80hLiTVGtZElhmnQDQ+aC7jZveDMA7fUF3GPLdmlTiMGtXPtr
:: HzhH+3MfSOIZOH19gUnViPwHoYnHYhTjHEN0asioI4aHGYdorvdoGKG2Hnpuz73Hm3p33I3vebXDUoDZl+0Skc150czua88/tUUf
:: 7GrS7zTQM82ByTkB+2NKK7mGSn7lrx8AgmQp7qqM0wNDsNJ1GvNiObw1L8c7G1gXhmozK2IIq77VeznUOUCnZ37T7WnGwjz5qL3L
:: hys3bnXlqd0POmtZUpu3pyqzJMUXRQbXpPdAEEZc+12CMrJnGvn6UfcHEBPdW/24gFy+cnOw8/YghJK0G+YE6OG8+o+xHypFT0/1
:: xpwQO+W/a5CMaSbHVXjQm7wZKcNsGH3TXGj8ML1RQ2/txh3NPUF7fRrcVQ9w3ZmHBu01mmExqFcjrVZoVys7NWNqZ5drKV8wHUw9
:: 6m4mHu5kzmIgOVZGZ5XOSqMMyHUr6CP40owqUCnL3KPls8YNIMOoye7vLsxt+1qeD3Rtk5L3bWB203w02GVoW3PXVw92dMs0pKNa
:: J9fr70ec0GgcPOl0nTD06OP+H1BLAwQUAAAACABVsIdd1nF5VkkdAAAFaAAABwAAAG1haW4ucHnFXety20h2/q+n6MWWd0APTdle
:: 71aihJNoJHqsXVvSSLR3XY4KBRFNERYJMAAoWatiVR4iT5gnyXf63riQtD2p+IdNAN2nu0+f+zndDoLgkhd3vGDLIp9UeZFmN2ye
:: 38bzA4a36TS9jcuUnRyzJS95UcV9VubxvM/4Hc8qvJzH2c1NXMQZ+5FN8yrvsxmPi+qax1Ufn7N0Hqdx1mdJXM6u87hIBnt7f4nR
:: 6xZdkrhI0WueYPxSTGP/YI/hz/KhmuUZW8RpNlg+7AVBsLeXLpZ5UbFJead/fi7zTP8u+aTgVWkeZ6sqneunalbwOMHSzIt0wfXv
:: 1SpN9qZFvmCTPKv4l2qeXjP1LS4fsol6vYiz+IYXsmkSV5yA6Ib6WX5dxtXMgXKOR/mhelgSgtX7w+yhz47TCTB1tqzSPIvne7Ld
:: NC6reJnqhsccmEzKPnuN94fnJ/iRzjn+zotFn73B2niBf8fj89GXCReg+uzXFS8A//1ynscJtfdADxZpksz5fVzwwSQvSj3U0dnF
:: 5Tvzye9S8HKZZyU3jQnqhXrZZxc8SQs+qfQbhYuHJM6qdKL7/ByX/F2e8Dktgs8Tu7F5Nk3NDiXX+tcyn6eTB7OxcZZW6T+wD+qF
:: pFI87707/Ht0/uZsfBb9/HE8umRD9if2lL14/vKV+mdvb+/3bNjyh11WoNnV8oAd/9yvU/p9XtyCPtv67SV8yiJD8NEix+TyIuyx
:: Zz+x0zzjkppBvu/i4hY0WpbYGnZ8cnl0dno6OhqPjtn9jGeWZxjHBvKkVNhYFTxh18DYPM24oNp8VbEw48Sx0zidl+gQL3oD4hAa
:: 6n6GLWHjYqWGpj+T6Q1wIQEObngVWVaP5NuwZxqnoPXiLp6jxyL+Er7o05sQIKhnGNi16oYROC8HcQZ9PcSb0eHF+OfR4Tg6OR2P
:: Lj4cvo0uR1jw8WWvZwfSi1HjPO8cSDXcNM745N3o7P24a5hBOed8GeoZ24+TVZVPp5iCaEV/0dbpqZlm0xziCdMDUQ7ACXMexZMq
:: veOR2tAylIB6Fuf0B61XSxIMul1YfgrUzyhNgitQWBVXq3IYuBQR9DwoUYmt4pGQt6H3hf6U/cYrH1jz+zQ4zR2CA8dyrCURq3xU
:: S1+X7H/+67/BepjsNQgq4xWxAUvLcsUZGs7SmxmbY23Z5IGFRIMAROK6ZMBwmoAimyMT1vJsKBl6cHg0Pjk7jTDV8cnp+5HfvAde
:: /fc26SveMeK7eTqFoImzMDrQclFtAK0kof0KFaWMPpwcj06PRtHxyYUhn7dnv1x6L359P7qkKflvDy+O3px8EF2d/U0Gi1tIu3AJ
:: IZlV5ZA4DkrxS1pWUX4rHuU2gghSCIUouVZMJsUW8D0U38RTBDAQkSlWU5URNJxqew01CRZdZcQmc56Fc8AP26Y7uJnn12HwdEA6
:: MdAMoGUjUW1RKaBGGQ7G4leIb2C5YVOO9VkWL/jQ8uIz9SEgfc7xIBfqgV8WxMfT4JOSMs+kYr9ij3rla+Yul5F64kmfPdrVrtl/
:: rnhJxCJQwKYQaqVjQxywWVUtD/b35/kkns/ysjp4VFg5P7sYr/dNS8VMD1LT7MXLJTCpqCWs0mqO5Y0L0C0AVZydWyNImkVYqaaz
:: of7RIzVCepJBnlyvbmOGKa9uQZR3B+yeX9+l/J6N4xVsG+AW/7gTZft67uLTwHzosT+wDynmADDKGKLpDuIkiayuDn393GfxfJ7f
:: R5jyDXhv+Cl4SmJFvlxwGFFJ7eVMGAvqpeQyDOIMEND0gDbLaDQDCF/MtnrQ/cOCiy0CmwBulIFDFXdoIwF4ju/jtLINdJ+e126g
:: IH4K/v7siHg9q56NH5b8mTSJyuAKkIIsL7N0Og06u74uQKp+H7D8x64OF3zKi4IXz86FMNKDPCvUe92vWhWZ6d5tP7zh8+VGG6Eh
:: xJUeOBD236eyArPBHLySUlC0i2As8gNGn9Rk4pI6mBdSnDovSjILsEkHxpwkwLQ0skVkG8EmCcQ2d1pNwYOV3y7hFZkXTiN/ojWo
:: 85RmLOedJhsnIJuSooHYWCw3teV3cqoRGdRdDYWxBZljbK1LCBo4F9JDueXs8te3xFc/MlA6zGh6BQAcKmue3zDaN2XxsRAvyv1/
:: PYddcXJ0cn54ChPm+CchU+fWxoLGxOCPRhe4Ov1Ab2xN09vGjuyrdah9cTvV8ItetTdOW63Qo7hCO+iYDGyflnnYawI0u2AhmldO
:: a0uPaGcf+i4KJOmJ9cifZCYoVa9fRfk0tN3d+UhaRm/5w1sOkT2+yB/uGgwp0+zNg9NCEXH0WUKgfwbJarEsQ/WF5vi47nlLdUhO
:: rNZ5dtoJ1foQSQMO7YLT/UNl8qwdHk61ns+IwpQAwA5JGQhyE3Ctee7SgP4adlKID2UgjZFdLZP7FAPnS7IqFIA+9gEKD8vNyT4Y
:: Bqtq+uyfgh7cYDa1ts90cI/N5KGDzsdAEKWhRvb0KRa5JlglfJgoLidpOnwdz0veAyMG/5EFPVfC6o6QsEJckqaALxmRhYl5S9IM
:: v6gfEZBfatFHghuTnkLLXMeTW/tOyAU8HGhTCG+N9zjQvyIyLhuQiS40xD45KBGsr+EfXyoTbirA/c7s2sXo1/cnF6Pj6OjtyQhC
:: 48Po4hKWmUVZOcvvM4w/De4e0XUdaBgcGGHBKrsFk2aBaQ+LBO89h963/V+9/LNvME+Ds1VFzkaiGJldr9J5wsJHMfa6N2BvBTKZ
:: wm3C9FpT2OyPm1eyHrDzOfiPM+nRsId8VZA8BXvHNDvX3Pd2lswYtalaIFJYIKryW67WFK9gpxTpP+LK2VMZ1ACfTuPVvBpiO+UA
:: XTTQ1l5QgK+25JbsSF/KXqaZkjXjThOxkEV+x5ewF9IvYfAzLGTsZkCmcJEulSms/X0hAcjx1hi4flDrF3/3iBjkKIIcSK1pOtMg
:: sEf0mujSKhgpe6AJQe4Xo8vRODjYSEGvnsOdR7wPAb0qTeJb6aoN2CWCdBSOgxyA07SikN7A5081Zp0942SRZkCb+FcuacN+MK+B
:: CE+532tBEyw+y01cDzGqBUm0KElvsGP+mIQV8cM6bcfvTk6j8dlfR6e9XXBykglUMAFUwiIMqOXCzMdrkErYZbUx3YR219ptrs1W
:: W15LcKDVcDAhAkRSsKZD4dM3hhvWXzSdbxUOcdrJyQ2VXoWoToTRMHRNhl63zQsPih1JUdNq9wrHQsRy9hE83IfpPYdG7QmUyoew
:: k0EV2Tk2Vn4L/SJ0mWt0kJckLJZuS4diEyCTZTrRVgLiAX8/fAfqOD858gwNKRdrQsD26pCNWunv1Vdsw2z7EoJa/HJ1DbHZFoXr
:: QgcsTyW8YbdwYSGBMbISGuyOLK0/mACNiRVOeTWZUfDwwegDjrgIF/FCJhz20li0O0cI0fBTJ6Ku2DaF6O4tQAFlk3lcluyDMKYu
:: pHsYmgixYl3f6tHyQwSPQ5IBUM031Wz4wihqevrzq57rbqTZNK9zrQGihFA0jWnRD8MEzYxrjBiY3lDSAPvS8FNbqaxAZ4ZSpV3n
:: Cbwwb1m/ofqqigcr1JbCxGwxbHy0hTSlgf/OBhrLeMojB1XtEMuZjCEQfnxzRAB3+sutuOUP5dDCofi8ooeT09dn0V9HHy9lQwoj
:: k4H18vnzmhXBhaBmH+L5io+KAoI+ppD3ZJtQf06Cs0BgcgK9IvIQ+Pk1ul/2r+NFcneN7nukf0iB1anVKn6XQJaEeNH09+zFgFJr
:: s7hYlSSak3gKxkScK2PxbZVOtSJ0YTqWAOlH59OngGcxorVQG9vQ84p03jE7V36vtAbMBAbszep6ld2klMC7QRSn1OaAPxeJjbiY
:: zMjfDLZq2j9i1HNnKXAR8iLB8ksIJ6hxDUmoXomgl7BOoP8klrIHHWor6R30ZPov4m+IVOjIfYg+XsapwmeSIppT8sosQqYbTWhQ
:: +k4IBcptUuRgjFSkcZaaRbBs0RC4J5xbLU5/4C6XCE2XXkxASO2js3fnb0ekseEfalwjGszKVRLP0DF7kDMm42v1GXnSetTc1fqA
:: 8Z7amGiFhZSkSCJVAswtuX2xm5htwPTyAwfKICz5NZ+vFoRi0IHAZ6MjRew/jKgLtkOMzkGqNxh+CfsRqE3lbgjaBcbS5thHhwjD
:: v33bPnCSXsdIr9Ay8jmf6YW6QNYW7SXpLI18QYq0R9Ys7ttpKnQv0nl6K+c4cLIs7cT6z/Apg0eMsm5wgyJCQV0Orf6RaHWxRLrk
:: T4CZJRA6LWFsCDxoZoowO5z0g8zjQdkmnKR+hgiyNv1/lPaoEoe60ZCFDU40X5VI+uXo/NnxyDolsDgR7dJpAFeJaKrX8yViVrEb
:: Cs9HArL5GJqBPCEdUjr4NK9eI4SfCGHddwR3byfJ/SeS3NPgVw9vqyy+Q7SGZJvI7QgT5odHM4v1DwcMT5N14Mh61wOTYRhK9A/o
:: r1dAxYx/+XTw4uWV5+JpZ0M8R6tiTvI/1G4/hAQ+uyZ7A39uIE56JK6e7nfq276fr5SZSPvSYF5EsoZO4KWxca0hFwlJEerOxl7T
:: CG8LdPrBR7FofKwt3o1c4etjMwpK6EEEPhamvKfUxDviZkveB5YR1jVTn6D7Ikfb/oqerT8gZLwl5ZqkSlaFdJN03tn3Ho7fXxyK
:: /KXKOffrg0KQ2V1BZ0rfNXarPugS1jDtw00RJ9yOeH54eXly+kv0y8XhsZModdcuV2eXqZ0M8eQ5RI3tpnGmN06LDUn+g9+2HKDT
:: d1KY2rcYlAY30auVQx3uOMhbVcyELUEnGWigTOrBXpfsExxGks+MIefmM6ISs5+u/GCJ2gHbFnSmzcwmBbT4GXrxIipaerm4got8
:: sZNIQpYvNj4R6oHCwWCg8LqcoSDLSZvYUiDp+8y5cTjIpOn1N2WmtiB1g7tCtgCInyY6ELFlJBllZBnCilQDohvpTQbnlIJAPzHf
:: Y3g3Gh/Kgp4t5uULMi9HIulDQyG2AlMmz2GHIL2t9b2n9Rb+TlMvpxBGxp9S8CMsCmQAQpRaCc/Qr/KQc7F6LgwIDlusSnK5Wcz+
:: cnl2yvLrz/DbHaPDpkE6wtJCBcFvIzdk8SkQyZcro8L7Tp/RB3Kpxh/PR9HFqK+yNUx0cI2c+2gi1ODCc2JMSsmpivG/kKnhrXjT
:: bNUw7vSUyydneXIs59g9usK9nq9jcjPYVOb97yjE73XyY6fWhTT6Vga6NmQBFGZUxkm5dTb8D9uk7jGbpFM7VPtdw3ZyVr0aMJ2S
:: 2u56K1iqgwuIsFOVjU22ab7amFW5AR0SmF3/q+c9vTPo526Mj3ptDlqe6LO/8gf1i3L7X2EQvpIGoQ7QSmnXbuzRPFHCkEGz0bKE
:: otpo5Ugcud2s1iLR87fDi1Oo3cue568nHHUsFQWyJaM9SBfoNi3ShQyeS0cTxgsoCa7MdKqq98jJhquWVitqs4rhrM1TLSLrKXQr
:: KSh1R/6CcFOnaZYo8d8RMK4B8iSagdXqycqSuKLgbuhiY3i65yQkfKmobMfASVnrwT8FcqIwsWT+iOvQrpMHto3Vq6v2kHZgMrBq
:: 5p4DqPdVlhW5jWpfuqB7xHHgkRjAN6Pp7hAtX6/WbmBD1ilQ1TSSdfCZWSiInAquV7crWVO9iG9QO3v9gOAE+8v56JeeXxhR8Hl7
:: XYTfLL52KzmoHtlrR2EdshXayUJoUl3NI9oNRN1Yvd72R/bCIzZS+tSXdHqtbZsKbVfnSrzK6TXUuRqJRvFBenq+qbgknuHJfV7y
:: m2gl7CIx175a4ERWIsk6BV/NbI1Ifmtk0pabioL41poAs6OU4u+uC6BS7Xx+x8NeC+RdCwQMLkma6gJ3yrGEIqIwFV5q8OTjk8WT
:: JHry5sm7J5fRk2lNlbskSJaEWtw+BVeqch096kX8YOXKD1d4bw0kmGf3ZPOsB5+XyKF0rA1koGALsy3zRlalEeVXbJJROdzQINVY
:: bFieLIuIBK9Kwt9Oki4jAz0eOLyKRZlxlWtF9vPhpahEtTjoDeISXl6JLPQWOv3uwd0q2o4J2EjYmBfxUgQk+XX6WaSXrxHMg+C8
:: RdFx6AVzKQwotOgCom9G7T7TCRGVRBfSXARnanlvWcXiyXG3WV3Cm5S6BEjlwTqi2a8FRd1CXxsJSzgMT+4UMPVro/c9/TB0H+ze
:: qAKn5sQTR9XRQ+v8vyp17EMY+o+eAJUDUyGBX5xtws816QrN5prT1rim6JzBT50/E18nSpdGVS+cjyjIbUyuoEmt/qBTlHDGIsP5
:: 6OJ5bRat611gLTo9177P0Ezt99tn2XeH9xnNEKgbrN/THslBbeNZJ4od2hz6wKR93V42r1nu1YAdQeRUEv2oWgbfSxPUPcf18ezt
:: GYXpqa7ppqA4bb1Wrf24gUGOS/zOvvcbdXvW0RnWXKW+ri0dum5Pv8v9HNYrHRuFikPlyvT3GoKNRPbQFXM6EqrtYVc71V1NWz0/
:: y1fzJJLJXo//hbI8aOFM2UhCkBVSoV1AcD46PQaVQ+6g+ND0NuPxDOGhFXd6uGO6c9Yh3e8z2luNdTtb10wX8eR+s17TscPlj1pg
:: s2GI1yXnRku7Flv9Fqu7M8hmQpi2NEU+f090sS0MJimjbAH3GFDmyp6/oPi5TQOsFYerWhuhKCs6wAEFKvJ0ULGLa5gqJKJmIlVV
:: qx6rlYr5+T+DWzU/t7FJ+e21nkYyUgHy2zlxhCyfnCpshNUCEhqlKlRPalFLqcXNp4F6X1ck9fSpmn3vt+SHvV2czJYa5g0CvtH/
:: a2S9m2f5ah5wOn+tV7w2hTpHFAiddxXqONVu2wt0RDStmy0nYiTFk/LB7KKsrvHm0me/MbduDRaKkhet/RohQhU9VhjZHuEK5Grm
:: Ys/04FBIutbKKcBoMvWupmyDm3w7ZvPBBWvqDJ0sfn+vq7pQlCUGIle2S3O/GNH3ZNoKE/stUd7uo5JaUvmKZOPk2mbyFQcY9ZGH
:: oXKeLhH/vjgZfxSlTx210o9OlaMjcxx0W068XF0v0qqLE+OshMvs6RovSLSt9s09qNOobO0MN7X00CKhtU8395didYr75YPiem/d
:: vznX/17Bh0ql+CxOasBr71Glzo3UseTHol4pnUs9XMaLmA75ZcuYXWOttwlq7ZucSooQOBY5Q6c2q4zvxDnQZrax1qXndwHGlqi7
:: knusDGgwvsjh7dUisKLDXkvFB9nMCkS7lFMfpaBTD/X0AflEKoe1e46Iwl9uwWCdwnZKcjmd6qkuhf1NQ3xd4qju7m5QCJ0s0JlM
:: +m0rHH1bkejWVIaJAjNpi9HJ1EUKF7mM4TGqBIVgCgT54iWlOYUvidqs+AaFXdY+6VZCv6vZMeRB+URiV9Tmdvtt+03Mk5Hmtflu
:: W2+X9L8Cv0v6f2vlpzGzGvFaeQ7NlniJ+hQbKqjVrGwt/NI1aSXqK7kTwRLPhrFbaodcqaAS5nqnCMxW61XhoSxFc7KAnP6CIsSM
:: AGC1WMQFzt3ip5gUGH4C0KjlA9Sfhq2VL/osr9BXpqZiw1lMO98dz2J27lDXgQL7UG9h1ffrw5O34sCXgwt57ssWiHqTIvSJKij6
:: 0WH0q8OYrSa/Cln9P3kLzolR3UNkglBiSykGWdQStm8NynKgfYcvnuNPzy1akjZAteVUq6aqgyaduUczpyucSJd0RMRDZxVrNEUR
:: Dl+9WpC1D1frvS3G9RYqbDngszOxGNPYjKHfgIvoFoxWPOkVNIoJXe7vO5aEMUXc1g4We25YzR6a93G6+STRsS7LRlG6qrLd5VSR
:: OLClzUZK3yfC7EN8LOW45MAYgd6Jtd6VNCzlETJziUutLgyI82+GkavL70tVMJ7acvFSfaXq1IL8MWrmaHDae1EWF6GcCKE7G+oh
:: U1UEYkMa7xkrpHFXCwjBFHrRq22Ir6dUP9dslLogwza5dUCtAneoYG4TzFT+IQf3jSa951h1s5ZP7pEqZvuWHVIiw7JPx1UATCKX
:: vqdCLzxXAkU/43xJbZNr29kYycKE6ZbSBSwAh80Q8mnLluv6nKvWnfLOpsutelz7G6WOGrX3V0ePNnSfUWKOstkCwnWez3Vf/5B7
:: r7f7Hsp++486PLz+xg1VVVH2wghskNga90qxA3tOnWqv8yxDDV0o6obowUG2YFV6B1MJN5XArgwuR28RAfFTAez1xdk7Gdou2d/e
:: jC4QkyND5d+wChttR0pTnJ4DSYXGl6Mhakdv8OpTDZU7Hbw5F7UMBGFKjG+P2lISlmozwjbIytqFERXRIT/yuGpJYSTVAaOeH+d3
:: UZHnlS0naE/jKstN3kVgBhEpEtkfFG7e63S6lAJt+eH2uTjgVJLeubegtEea8E7UI0CsfhdCBUG7FBXKaw4QlE5jFaFKUWHD96kO
:: JOh10b17X9E3EbwLoK5n1DS1CPKbtp1CbExpX96s9E0za7mAqn4OFaxZO5Yb6KucpCnWeYnVerfpP/rW9npfnKz5puWInmHLidHa
:: mkgaXpmT2KKXf0jPg6ADEl3ROhuWG2urbbcYeTC2Vh5O6qoaxUHQiTdtb+w/Wh213je24jfhrOGMa5z11TnW+qK6cdl144EDuddx
:: tcEujH6pujRY/XvC4m3BiOD84uxofHYReafunZB/b1tGbBuAjvyXab6J1MSlBAg5FQDR4LqIFHioj1J6nw+E1KmJH5wBH0lQrSfT
:: pIWkbjW1oAYYSV66Qu2pnADFebg9k4lTsuZcOaaDuy6InCy52F86Eq0iH5Qe016/uYDpMjq6/BCdH47ftKgEe4XNpo59Ok5HEa5h
:: 0Lzd5llJ5/JrN9wYuw43PZHeK+8GNOsLeUi7fs+jPYVNN/tI5VGLH+iwTOtJvFrccukW/3qluRqbn9DkqnHctHaQqOV8VXdzde7K
:: zl+8qM96AwD3bJaF0oxLbQa1dm3yT1fGvl7SLrSTdO0c/LIZujEtlNlk0CjmKM6dPe59JfLMQTUHW31mLqlpRcuyjpNaB6cShDAw
:: kLeVhQhP0MTRWJ9Q1oElBdB/LYCuOy36hkJRWP0mxaH6bry34lC2YSZ6sW8loidRUGE142lhDPa+iBfKd+CVZ65MomvajJBR5clK
:: 4cg50VHRSB4v1645rsW4EXeZilrW2KOT0lYHkmrRTQ/2GuXshgh1aItyt+plJOtP8VJ6o/4IByBoVf3dvFl015JcUe+0czWuUo4J
:: Lx3z3xkVRroAKEGvprjKCO1eOBcJU9cWubsJIup6BVAq7RUgnZI7NcaPehA4AwRKOygC7L69gy3Q15uVrc3oQ2BWuCsK3TF37eNP
:: YZdeRv0pYbZFXWuKq9/MppdaV73E5vfBRsXWUGqiOrmQAlCos7+JF+EUepxSwSTE6F7QmvTTp3K9A7gNaeSkKOU4shha3rcZtn8U
:: K9co0BkLGX4Cmh4o2uHH9g3zbYoB15hOw+83UgSCJT1x3dSntRPPm2ojOi533JRKaJYXlW2FRW6zwoTAZVP93NbchIJFYxsYbmna
:: iPGXu5yQaUtIlJtTEZtTEuW2ZIRzWRNFIfWdjip3Xs+aC7dAn+lz46ImeOlDXjcMQHnrt1AXhmqsQdFIeJR+xkP0U3HPq56bgTCM
:: raFGivDV/c3qKIHIK5sx3Ei9zyZth/7Jb4cUrYYve26+wJcR3sUA1sBKkzYDrKkWt9tcHkxt0izdU2mQx2Ux2eG0y7J+lk10NNpJ
:: mAvqXVqKHjU7Xf6fEAO6t0/UIMjGPZVHd1XRvgZEks85XkkXZXZO1lzXWZ+o6uXPVL/EVOlakG1zVc3VZGsqcd9AU/PVcQ3QyK22
:: 0pLQ24uuKx4aBg5Rst+z32htLR+hiWkW3RLZA9Z5AYAKE5lDm8/UXQXfYqd2HP/ccvnclhsytEG9+r+YsUolNsddkoter3bacSWb
:: gW4INdaX9L3xuW/fjM7uPgGpwjFiDgm5/l+TeLDrHwHAvT/eg+x+oCHMc9iRvWgLQuuSwDFuEDlSZnNg/4OcWbWYi3EhO6KImCmK
:: RKFFFNH/sBBFqmhb//81dyn8HFXNoh4GxQpcu1zif+PBbuoaxDdnl2MccESnoXNbfm/vfwFQSwMEFAAAAAgAVbCHXZ+zsnb7BgAA
:: 6hIAAAkAAABwb2xpY3kucHmdV21z2jgQ/s6v0PhupqYFmvS+3DFNZriEXJm2JAX6dhnOEbYABVt2ZbkJk8t/v13JkjGQNFc+AJZX
:: +/Lso92V53lv2Yxf0xUVJGMxFYsFlfB/xqTiYrGiikT6leAx5fCvuMZvP04XfEVJUkjBW0RRkVEyeHne7Hie12jwJEulItd5Khpz
:: mSYko2oZ8xkpX1zAoxUCa1GauCdmNqh1BuatfE+sW+SUh6pF3vEcvs8zxVNBY2cqTMWcLxqN3slkcD4MTs6Hk8HwY58cEQ9eQSgF
:: 8+zLz73REF/cUCnc4qQ/ej8Y9iZ6i2Iy4YIq2NNoRGxOcvadSa7WQTr34a9QATjIuiRXsknax/jbbRD4QPjjUpZEXIFkgdDmTMIi
:: ohrRnEpcWmmPC0lzTsDejMpCg4dawvkC3DAxdRZMBZlMQ5VKgCQwq35TC4JfQUIzFJ5rSd9zrs7W2kmvSVJpdfU/9YeTYAw/o8Hk
:: q1YhmYIkWk1aRxVhy2487Z/1Pr6rtjZLYCIW8ohtY9IiiC14m4O7hVBdwgVkLaG3gX3RdTm8hHdTiGCYCqbBxERfai2Q96nD9Q1X
:: BVCCrgCwAnElOVUF0aYRQQ2oTADPLgEiXxdgMWOIGQV+tgh8F2QJwkBc4aDm85pbhOfaEWMVP7W3RxiI/3hiTBo2t3kOxve9L5p+
:: g+Ff46ZLoaHL0QMsA6hR7hdyUT+fcDQBLFzKERcbmY2q0uuYZJNnstivYiw5cOcWNORWg9d1ylp1iXqWQa6+sCVNQ0w4SG0fuS05
:: e/pA2DC4SzYY6WTv9+Gi0y0QGEWTGV2SpWYN5t8CRK515WIipBnlZAa8yJ8CWpm3CjXBbkyckLp64OQFOXRioLaSPD6qn4Ja5HvT
:: 8LRU7E+Hs7tH+InZeCgj3qh/0QfpU8dnr77xfodde6N41OtdL9FYa69DeGodJQZiniIJllSsKRTiEJKsGj/jzBajdz2yreZRr3St
:: zIpZzMMgS+F77T9W6qqevAZmg/8rLnlCVoyEMcdyR4HtZMZzqpvMgq40r4sFhZoIdaFsN4pHdIWl8ZpiK/+J/rLDyHpd65pyaFvP
:: U2peRZLdTtXFTG3o+x+trNRroWa3NAlUmgHc81T6+jFMowc69ojlafydkWWRUNGWjEZ0FjOthGglpBxiYCYKeUaFepYTp7NCFR4A
:: 1soaeut5zQ7Y4hk0hiKDflRH1gbzpfc+mJxfDE7GOnTc3dp9abtunNIo0Ga+FSxHvuW+1loP1GDiRIKIy66evarkf/jYHyONx8Hp
:: YGTk5zxmm317Vzg4G7zrj4OL/ihA31oNjShOZpd1QleMHukpL14TQHNFrjZsXJGr1zrCk/PT/nH7eQenxisoy2JlXCGwFTxIZlww
:: opaMyyqkn8MeK3KKs2YnoSpc+tL757LX/vug/UfQnt69av326v5Xzd+INTeaJOU5I59oXLC+lMCquTcQ32nMI8MUA/ud8+Deq1mr
:: paHDbgGt3N9RfwYRD1N1BshE1soHuxOOh2R4Ttda4xyFwGJNM1o1iABscP4Vw6klhxmZRX7dh0WczkD9nXa2BN5r1pyulDzF0WHq
:: oixTp12Eb1lBRJ4Zg8+AWw/5jiRhEfhtLgednCZZzPzKG5glufCh3viHrU3CNlskZmJDsFnGU/IH4NpHU7B0OTXkB1fxsoLOGS+q
:: wKHSJggm4tTBI5j7KNrBghEodguDs4DQoPodeYWat3+3YJaA8pyLHEbRkPlaFfgKvjTrM4B1FBgCt4fISG6VDCNR1oIKQfA9MP2h
:: SvT+eH98Xv8ssPGsChFyck1v6ExfYmYsLhIgE403e1JMM6iSMGtD21HUHcnS3cs7j0dQ2r9d4u8U2qR1ziy6J3yV6jtBbt7Yh+m9
:: Tss3zIkLbGpvZmEqWUBFfsNkWQR/ELypcuWO7kYLdhcSeLJiXIRxEbFgxdZdMkvTuKqG4zfnn4PecPwZyuDb/tegdzapF8QHmvsQ
:: b9IO1IiX3bpTuXTnvbYxBDw6xmmr53U63qlH/jUThQM5YoryOK8IDHBgjYCFA0foOnIV33IWg6g+aKVt3XzAZb/M1iaB8YhZ3W4n
:: XJewTqBTuk5XKo8wheWOMj/etFHR3Kh6cUQOzdlw2lkM5eWgdurA4p23AUmNTtZkYPii5zmzAi8rvTisuIf72rncyHHtLKLpKoZS
:: PRaLxyIrM9Kh0HDK81tWNZUqivzBCuWyUV4CkcVY77Be+haJl+WW5+Tw4KBFXjXRW7NkQOocPDCl5UWSUImz7dadTu+upgYQ0Ctb
:: NzAbnB2Cy+ft259M9bxoZIxf7QdkzTGFFhxCeaILnPX00pZYRvMch9CFpBHThvVRu+iNxzA+Bn+Neqcb95P7jWGyJHBg4MdR0uTB
:: zoX/AVBLAwQUAAAACABVsIdd5TDlG4oGAADzEAAADAAAAHNhbml0aXplci5weY1YbXPaRhD+zq/Y0XTGUkdgSKjr0nFniE1aUgdc
:: Q9ymmGoOOMzF4qTcnbCxx/+9uycBQhgSz4Clk/bt2X1273Acp2eUGBsQMk4MaCaFEU/MiEgCkxNYsFBM0ttppICFIYxDwaUp6ySO
:: 8WoCMVuGEZvoiuM4pZKYx5Ey8EVHcnU9Z2a2ula8NFXRHMwyFvIOstWmXPpwgW740I3JGAtLpavmdb993r5qdvpB+yK4bsEZilfG
:: 0TwWIXeV89+gWf6XlZ+q5V+C8vD5rX9Sf/nB8UqtmxaK9D9ftfYJkcTwuebXq1bg/LJNEqnc95iq+aep5F+fWr1+u9sJ/mx9flUM
:: Bej1E/v2TfMStTc7vb9b10H3igR7KIKAPHGpuXGfnabjg/OOvs7p68J5Qfe6nf519zI4/6N53XvFyuD2sVot49cpfkb4GeOH40Jt
:: evv483SIlksfm/8EH1v9ZvDuc79FRmsn8CPUqm/q9tEFPmpf9tZP31Trp/ZB6mwvOO9+6vTtg6pdzyBrd953KfZUY6lUmvDpqoh4
:: YPijcbGCEt5IUzxnj0HIZQOrzaDET9WqB+XfQBvVKAH+YQWdR3LBsSRMRMtYI779H8OEyTuuokTDOJJGRViIM6bY2HClfVuroyjB
:: b9R/Z2a2GEmlmIL1AISGTiR5aoj+FDeJkpC9R76iS0WsKzoZuY5jnUhD8byK4nHIxtx1bhUlCZz8klwtWbddr5SzRUYGjQyFYRGu
:: mCkjxiJm0gRi4ir20CCzOxDdpJzkNmgZqTneP3HIiUP74ldQTGiu4YacbimF7EUSC2kZncNujVSMy2eF5KEP66ydndS9CpKeqywo
:: hFZGBnZ4WkHCj2cu6vNyaJM3OWdc52rLX5gn2sCIw9vySR37TDxjMplz7E0+HAVHgO4flY+2/N6CFq3tlF90z+UaSVuAMTMoiwWI
:: BLpKrwcI7dCHkI14+A28ddYqJ9j/xFRwBS5f4HWA3Yz7WWMM0iUx8THdai6k7Z72FW+NNSbhMNan1S2MM78zZFH6ELJTp51l+dlG
:: 9VKAakHddRsqpNSUwsIKXoFlYVh148EUW7wZriFpSZ0oDhuxFb0oTwymAvVysEJYcjCoVqo+1CrVYZ6XaCkvRrdnZ6h9h6L0RkpS
:: tdw8TDG0NsjpNET+OOaxAbePcFs0/BwyHjBNbxyqyhV0udAs7RFDsJML5fOZoeFWETqN+FuZcTCScgbOKwbySVLUzFwsB9dih3Xk
:: 1uiCLHg+1L1iCvUMh3P0EEywRHMVTwV1z5d61XPfVNM11JNvxdjX03Ua3MFoafhaYmc+2MqgaU3U8cnMpjB6mTvA1EgYxdQSPvS6
:: HYhGXzhSxyKY8gTYHRMSOS+5NtjnjzWKHWe9vUw8R6jjMBJG7ymanTp5fslnRmhSz7Ka9oGAOZic1mOMPuKOJucxZcWKRIlpFIJG
:: bDKLtDW6x9xQrYdCW/wrmOS5dj0vbfiUg+HGOt7uNID7Df3rGf1z4aDERpz+CCohE55/MRfzwseBGIUeUWuxC1kW0wDVUiCL9QMe
:: 7uhxsRD8lGmet18FObBNh5ScC89DrQj2msd77BB0+/UPttEieLdmk80CrVIWFoNGrToc5qzp/cEXNiwbrTmiZGWAPuONSyypTJJ5
:: rF3U4wO3/TBgeizE2XuGxrwKUjua4I4gMdPyqYMY/FYk2IFatCU454bh4GG2q/GJJnkxT+ZgmY6FSpQp9A10p9gZmNQPODC3O/um
:: lNc9ngbhcHfq8UeGFq0OdCBuQDaX4WtCzMVNRftCk8rm8bvj8+MLKri0p8twmafuXlKSBKFKXRxR2tl3fk+/zoJcnUZWqIxDziSf
:: NPbG+zqJc/zdGP8afIO1tV3WFg4I2QC3mgqVfmCMr4GmHgDPVvrF2bK1yE/SRXGO5pAYWGkKu8DGHX7E5hA1CnvBnCskaFMt4bUD
:: z7aVb0SelV0Ur0+gaywyGCqOdzhMlM3zI3uecSQ73vLgS8zvgiSm0nGJcg2wFPVtl11t8RrbtWN5tOmqxBnkxXQJqR7kJ19kEz6e
:: RXigwRRJ3ADweWyWdvOOTFBGw4MwM/hw1fod0b1DYlnTReZYrwoTr/i8kiokfe7IuX2c4gFwgr3nEIE+7Tg7xWPlejvOUoxS9wT6
:: t244aDcPTnYaMVuLFepTWCN5x1zHqjkmyOmstLqzN4x+VBjbLfNxhMMYf2cwirO54x0OQtLPEfhTQj4Oq3jlDlh3HK/0P1BLAwQU
:: AAAACABVsIddKaow32YGAADiDwAACwAAAHZlcmlmaWVyLnB5nVdtb9s2EP7uX3FQgUFeFS8J9smbOriJsnrzS+a43TrDEGiLthlL
:: okpSib0i/31HUpIlJ263BkkkkseH9/Lc8eQ4zgcq2IptiWSQxyRdw4orDhnV72siSAoRTdf4+DgejC8uJLgJj2gM34HaCCo3PI4g
:: IoJBr392K/hSccHSdbvjOE6rxZKMCwWfcprTcqC3kQhlWivBE8iI2sRsAcXqLQ7tgtpnKFTO99K9B9dsqTwYZ4rxlMQeTPMsptUp
:: S56u2LocRYtWK7znC9kFx5zf+UP/n5k9M5YikFTCMwfO5w74UJNy263QmunDiKe0GIVUCC66lQYzRJhXIo9cbGl9tbK0MzVvlWir
:: FdEVhDEnkQV2290W4A86bZgTZXwNkm5JzECSe/IT3GOIMEBKkHiv2FLCD7BiMQWrpWIR2QKJiAcPh3ji0ajHVrHVlqQmIPqMdcwX
:: JAZ7sAd1y8w6WxVzwCSkXBmVgYuGZH3Nqq5/BFW5SAtBM6vE/rBswlq3oQiVsRZelcOYJAuC4dmQdE/QfPRHxBa5yjdoRqtCQz21
:: BjbqHY0RDsfXwSC87U3fdeiOSSVLv1YKEiYp3KDjRlzd8DyNAm2Nu3KGNT9GTNEkx8O68Pll+CenXeFWRNEyLjLCfXlP226huyXN
:: FATmgTwBIvVcVzsg5Z9IF94OgvPzCzhDAiQ5AevvBRVEKFYPr1VWUSFpxMiRPkWYfE1yF/Ht4c0AWRou0Q0q5It7ukSHsYSsaaiT
:: smtSow1nb0zezUy2YBrOK6r+RrBIbIvSgIkc6Wip3FaQCOc3TOWYwhobFSViTRW4kiQoRzOqzYmoorpkdLJ9u2Jo6dBGgpTcrKh5
:: RD0T2QmawhJqg9pwBP46Rs2m1zCOhWMkEhPPNHs6mcDFpXIreMlzsaS+dubBQ23vQMZkLf/x64HvD3+9+/sgoJf8hKUNclwNend3
:: 4dV4dNO/DkZXQeeBxDlF1taQlzGRkko/Rj6/sHnUGwZ3nS3dN3chTRZcUv+GxJLa6fbsfG6N3XjwiKZamztYr9eh3JCMzrqX85ZN
:: VJLQkGDNQrEVRkG5G/geHm0QDGEkrnxOUawL5xhwAfodWAqnVCxNe7IhJrtQS9ZQOv8XxwC90tmM0cQbS8AWby2s92Yr3lpLLI8s
:: ZUmewGuIc0y0cogG5Fu9RWICumRBmKZxxiUiWSO1Kgu+05oUfsIRld1aXGTIItQfrxIX1zo4gR5uNyJeuc8I4ERDAtlcoOhCdtpm
:: TV6D9jN8iT0zCzZvljzcoViK1+/zU30fzpvCuwsP9vi3u8TnJWrvWvUf2sYhD1pJbcpuv9s3TCmA3d0l1q3dRRvZ4u71+x7ff6gT
:: qmnDbTC5G4/CYX8U9iZBL5z0pv1xU6cXjTAs8U85rPRELRaasjO9aw6vfbioVkoiFmu+nnCbkx4IfVOY5PPgx3ZVMkwt/exYcKdb
:: nOKBU+63JMSVcuKpqLn3ebSmLn2gWHmxz0H6m+pqAbq1eovkmpsSvOA8rgpvLyNbssELUrLYFt+EplG+1cV2GxOWNPs33Z0tY4aH
:: /VKWWIzV4XRNBOcqGOA99W48CpxnF3rhPmdJ4xiyDRZeZw5v4PwE1Nvx+PfTIGjJ9ovbh+8H0/7tIEByjPFxGsnmr8G6OIE1Kin2
:: H1B0OpyACf6aTnrh3dUkCL6ApB4Q5XU1jEmmeFYztRA3NbnsAUWeuibAh+vsFfxpOknQl+caWzWCcUQmrKigaXXvJzRZ0AVJGcJi
:: 5yoVvJtObw3A40Z3hlOR1+5HaxCLvJppSK/qLtPXre6WO3hHu4e8bvRvxUVp8u7lnqFZEKTCbkCLO6ZITYbBtaOde8x+T6POyjxC
:: vlN0kI7dNDxsbCBHi06eRUTR0KLYrmhJdEPlHky1Chj4g2ZFA1ZvFcoe7FvOcN6Peh96/UEP2zbHw3Jg+g2nWzVeT8+O/mrv9016
:: BJPJePI1DVYMP0zio5jawCsit2GELMTwW3Ki+4Q6Zmf5+WC/dqovBjt83peVCz4cfw25tiH0dQp4pqD7zp7H/MwaSAXaEhGa8NTX
:: VG4fQ3YK9UplNzyPI+ud/fPSirUyxMqleNeU0qOaWiXy4Tr5EEz6Nx/DYKQDew0kjQ4YZlQrEeyFrX29L5x+vA3uCg1par4wq5h1
:: wXyFPlP1xRb84FUbrSxXrvu1pG63W/8CUEsDBBQAAAAIAFWwh12gY2W8lgAAALMAAAAQAAAAcmVxdWlyZW1lbnRzLnR4dEWOuwrC
:: QBBF+/2KARstIgliIRIhgoUQ7EwjFkNeDq4zy+5sIH/vBgu7y7ncx4BB0dGpzLdFsTdxolY8PxLkDn33XIxdbtysL+HsE62SQ68L
:: zrcHs4Km9zTQGwNBtMgjDKICrl/0iB4Z1uICCaM9Qmp1CMQEaUBjgOmfLuF+q5rqWlfn+rIxacmjnZXaYMT13E7Z74T5AlBLAwQU
:: AAAACABVsIddgPkJVkUAAABMAAAACgAAAC5naXRpZ25vcmUNxzEOwCAIAMCdp3SQJxEKRE0sGDUk/X172ykfxrlCTqzutegNll3N
:: xRBG1I3AS1rPv0+ojY1XmQeI5isszYgQSponwgdQSwMEFAAAAAgAVbCHXWv6+hoAAQAA6wEAABUAAABkYXRhL3BhcnRpY2lwYW50
:: cy5jc3ZlkMtOwzAQRff9Cn/AIOXVB0uXFIhoQpQidVmNaiudUjuRY6uEr8cCqajOyoujc+/19GgsHalHbQ8kQKOSIL9QHY6dkLN8
:: U77HSZpBLQdpLLJcqg5enuqHfPML54vlCngrtQ9hvPjnnBezj6aKoiiGtRPEdr6hG27yH0tgR5ZYgyeF9yQFrr21pzOOAcogl1di
:: WzlYNBS0zaGh78+R1QYthqELqFAQstrZibiEZzyjYZVrTXcKdq6g0BY1q6VRPjdQH+FVamGQvbnBBZ1xBHx0bO8uqMVkbhxDTgoH
:: f53ebwrUBEr/ec8mWgprbJ3XpCW8or73MtiSRlaiufj3pv4AUEsDBBQAAAAIAFWwh12hkEOoaRkAANJVAAAVAAAAc3RhdGljL2Rh
:: c2hib2FyZC5odG1s1TzbcttGlu/+ig6siYgdErzYupgSpVJkOtaULakkJdlZrYsEgSaJCAQYAKSsKKyaf9j9l33fT5kv2XP6hm4Q
:: oCSn9mFmKhbZ6Mvpc7+Bh9/5sZc9zCmZZrPw6NUh/iGhG016Fo0sHKCuD39mNHOJN3WTlGY966ebD419izTlg8id0Z61DOj9PE4y
:: i3hxlNEIJt4Hfjbt+XQZeLTBvtRJEAVZ4IaN1HND2ms7Lb5RFmQhPbpMAJ44Ie/ddDqK3cQn//zHf5ObxA2i2HMzSsSEIJocNvmS
:: V4dp9oB/CekmcZyRR9JoRO7yofu67b7Z3fEP4Pto0n09fjveHb/Db2EQ0e5r2qH74xZ+ny0y6ndf77X3W+92cSDBr97Om9Yb9tyd
:: jWjSfT3a23vXHuPAJKE06r7u7O3uvWU7jsIF7NgZ7XojWLECWP4N4BjFXxtp8DsA24XPiU+TBgzx56PYf4ApMzeZBFEXFo0BaY2x
:: OwvChy45AwQmdZI+pBmdNRYBfHSjtJHSJAAARq53N0niReR3l25Sw+vZB4D1ME7w0p1WxxP7wem02347F4ciNWmCkBV3QITle4zH
:: cMqUBpNp1t3ZxdV+kM5D96E7Dil8c8NgEjUCgC3tehRhPSC/LtIsGD80BPG76dwFoo9odg+4OiBz1/cRES3SKYIzAoA0aHcKjx3G
:: Y8aUDk4RsL5ref74LV8xAz6BmRLYSRIA9fHfBoAKQxkF8MLFLEq7ZBZEM/drbafTmn+tk7bTHic2gX9ggTvvttmtJdD4TYPb8ZAz
:: DSxylHEid9swO43DwCccuchvtnzaSFw/WKTdfdwtXtJkHMb33Wng+4imfPtpx2APBQrcnXDoNIS8Ud/vOdX2Wq2DnOeyLJ5VQWVS
:: 9gkqlhEeQc7cUUgBXibj3Xar9Rd1OiA8dOcp7coPYgWoggyRKC+2j/dq4T0y+jVrsJO6IR1n1fd4PW6DUO8fEMBiFoA+EatmgMxQ
:: nWOyTjtnHY4GJvy2ib1dhj2duntjd+wJ0LIEZHEcJ7PuYj6niefinUKaATYaiC+8jaOYJUuclIYFbqGj8T4yjJjghYF3B1O8RZIC
:: YPM4yFHrzIMw1Jg6iJBwoHFi7y5nC+QKxlEmk717967AKe1STmEHnZzenP3cL0Dq7Y53/R0TZUz92WLV+7Pr04vz8/7pTf99USYo
:: HXn7uaR6bzudtlh207/6fHZ+UrbI3/P3zAMTRiG27vTi8+Wn/vqyEaVvxvvmMtTKat3J+Wn/06e1ddIKCBjfujs7u/tizVX/un9T
:: nO+PO+O9chZii677P/ev+i+71C8nV+dn5z+uLRp7o7ECbW8EbNkRK87OP1y84CbLBtDow9nVZ3b/UlripPOLm0HVRAEuTrvsn7/n
:: 4OoTmJW01YE/nZ/8fHL26eSHT/06fu9fXV1csU/n/9k8KazVMThagJhHQmqB3adg9LKDNfUvOf+t0hsm6+/kQ7rK8Eb+Di1KN4pi
:: mexxUBwfHCJuNpVKY1aSjjqjTiVRgft9psK/NoQpJaCivBpox+WUNEgbLY+t2QB3kcViLV0+14y1O0xxKrtl4EYzFk/qUHluMJvk
:: irzDdIoA/x3bKB79Sj3wVIIMNPoSMWXinSm+UonhCP49jmeNIMoPdKL4qTOfOEFq55c7KXJcUNRtudRrretLBWomjYmuPIt2WM1O
:: K7i8yMrcyjeyeN7NN2CTN4jJ6zCeMG8HGYyj7s1uK9+uuw9fSM5TYn4QzRdZwVIrdmk9ITMGGXa1sxijCTvyGimMhj1OwdOPo+44
:: +EqBgYMIgoeuKXrJZOTWWnX8v7OvOSNRHNGXUTA/mTNTjpV3reX9gS6GMDAVCwCiDG6efo59N/wGmHd2/hTQynozxP8OYuHTr92d
:: VgG6U+5u6iTLr7cviV64X0GtVPiqhje62X3lrul40kBN9Fz1lNA5dbMawgAqIwzr0u9u73O/G7xuW6iuVoXqUgePAxr6EJ6OqO4Q
:: CU/oOT6eEDShBNec5l3lCuWnMXmp6yPgzYECrBChXdMPe1qK3pZ58gqGlHolkc+aBtLvKiI5XaYZHlE8v8F9ddLMZb6pqVzx34Yf
:: JIAJFBdObz10Wr06bIrA/LApsggY84qcAk0wYD8cHWmx/TUFE0FJ/6s7Y2H/WjLgsDliq/xgSdjePcuAqkT0lE20cCWeyL2LOGI+
:: d89yE28aLOlpDJxLgUtqtiX3Lsp8Z2enLv9z2h37QIuWDc9gffYbGwA44UcRdVbzhiYgDnB3vBoDrALKeE6ja6EN/h8hfA9QMYIS
:: eVgBLuCPiHihm6Y9C8NyiwS++HQEJAOSwwRGoyYQSZIeif2KUQ1nMztkyV0w1rWK1OSa1NCOluCXayAxCCVxUzLn/CG5gls2PCGL
:: 7yyCaa2eNYdD7mM8Ajb26DQOAZqedeID3gnMoxGpQX6K+HTsLkJw0Vx80oAhm+WlSmiRukt6gyuBEBIcHU3mRftJou7K1JC6rGb1
:: 99kFFc7YH8itYTYDN3Ln83IUWeo8cQITVsnq2jjDMh+GB9POEROya5qmQOy0QFcDSl3XvG21rCMeq7okie8BgQSUOsgZhNmUwH0F
:: AwDZO+o0lhuQ3/A70waHWQL/TY8uXQzdA1iVQUZvysauMzdbpOrrL24ScV4UA/0lCHf+9SOFPUZgZvINvDih6hv/0MQDm/xwDRiW
:: h0MkpwIZSIeMayoxp2ncQJFXLrh0IThQNJ7zb2XUMjIdqGCFSCIHlNvczdmYEnVXsBSKp/g98o+bWOOKTgJIO0IkQzTipOuCEMww
:: 3XuaLlEQrmgYuz7IbL7C8dKlEowXsMTZe0W6c8gs52QHnlVfPrlpBlg2GOV5hNZBfDax9UX/cgTPP5TTHanOVQBeFePWG0ytI1GR
:: wsSNfNJfBpCg9CizzC5kpCT7C5Ev0ZPMTxI6phYtwhD15RTUBiwv4QsdOITBUtCYt5IkwSf/GqRQih01um4KMV6xcoxl0yB1GPSO
:: AL63jdBvw14Y1cglZ7OJBUiEAgvaKGUvcsWkBTXa9sG4RlFzOhlYHqjj9Hp4oA3Yi1OqeReGEdNjkJxdTBsGAZJyN99Kt71Qf3hO
:: Ltpw5l6M/1yJMYbUfZkIo7plkD2Q793Z/ICcwy5xckd+AN8XjyY594PX/TOtMtlrxlDZO+n3KA4t80/RGd3PfdFSTy+hgHGdGFc4
:: QN5z/6Tgj5XugP7JZl9Rz45WeYj6HBBb2LPCJyyFYY2lTnGguNDQVYYaEJT4ATSzuoBgMcVCuxVCJqQh9ZJgnuET8LWFq9cDHwVy
:: cNfgNYKqcEAIzoCDapbwJJlXyFw7yyZ//EEs60As57oMLGKPoCI7eAXjwJhggmjqwWANxKh3RK4zrEzWUnJ8DIttB6Jf9Dprzdvv
:: D4+s7S/NSZ14OLH2SKzvra7F2NGqW4f4Oczw4xF+nODHbWsbPv62iNn4No6/fvPuwCKrW+8LRM0KhvEsuwlmFOEI0phBAn/JMYno
:: PURPGWXDThZ/wttTnCsghSpv48cf4LZdYoFit9jF3PQh8sh4EXHxcedBbe5ivSaegxvQI48rmzwyWvHjgWVh1L13AwCFZt5UTH8k
:: juPgmroo5UE+AO797w2G5wZHdJeTpk6sUy7ojRtw3GEYvV5gJhdhaP6axpFVx/1quKEj9kMiITQrsmLoICQYkxrA43DPgICOI29b
:: bYCXpGB5PqFHXrPOoqWLusfNowDHgpg5m6JTi0gDrz1OatYigsTFFMrNv4MSECkQfsZ3eEh8Z6+t4WjApxhs12wBV0KzRRKxcbxL
:: jQ2vENsKzzmAs3QiMQz1+cUMdTbwaj+k+PGHhzO/xmIC2zQWQAQLzYV1sHkpD8BKFrNMyrNWY1RjsxsKqsFygDoXmpVxszxiEteS
:: 4lh5CoZwtgNkWlAHWHVWE3g05Detlt86P8L+VlQ8B48VJMBMmCWpPgaKT0upbXhHgS8xo2kaSKuxIXRrUl5O6JH2E0Dl3luRPsDw
:: x2RY5dIJd45sPQb+aoj64DnOX+U9Czokk4kO7aZSebggDwAe0HA2z2pwLBuABJVaBZqKBZgUAoAukNbK8yZk9CDzACjCmg7g2/a4
:: wraFAPIJXEZRrw2b8G+T6YGmvFOToaCpQB6iJoMUxzT2ASuXF9c3AALGDF3yt+uLc2AAVKXgqoBSF8eiSrJLUbOGGWbvtTirNs8x
:: xBQNoGkcJLPakDsCW48wYXVMbgAfWlACpaUIA3CWGgGKwXXdO6qw5pALzJzGk5S4kGK7o/PMGdrPwYoe+ABmgAtin/50dYZJLJAR
:: AfCqye5RgqpnI0KLJk0GUbYFQbOqQOPLrQ0AgOVLstpw6zFx+GTqr4x4lWAES31ATAXEClZ0wmtp4j2ppaW3DmoiQT8B/j14ekWZ
:: VkEH0lLihT4JJEsTWHY6niivROLs5iOUrj8OPpz1P72/hqe37Mxbiz7QwQTauzyKUtR/oORH9g24CW8KyTHrS13MRRM7eHDvcSZk
:: WHzyd/e+ct48ALM/WMzV5EscID/NS+f58X1UmPkeh9TcdE4pzEtmKU67Zt/I1efr0vOB3QcRpIAGY3C1Bgk6DGxzFINzGCcfYJxc
:: sXFzFaSeUzpApMTjMbCvWnaFDwji54I/yCHL4DmI+8AFGL0sP+5aPCAn7EHxPEi0g2IYANsOQADdfN0le0A+g9yewIPiOnan9VXs
:: SmVrvhwYVgYYBPwk6Yh/gKR/DdxqJWA6B8H4E6wpQqOiXRnWlluP8MyBghMzIeD8tlf28EAX4kVIMZeDjuIFKyA7d/QhRWAcvF3s
:: cVg8mg5GDwPWksh9O30XKD1XbcKr0gOmLLmp0pdvuhKLMWwniCKafLz5/AlvpAdyMl3CqzHW0SWErV5VIKlFNOvLmWOgBU2Fx6y6
:: BAENq28dfXa/kjzxyce0FDcsGEAZbXAvpsh8d7TALgwLq2w9q21hWbBndaDHkrlSPYtTSl+5MrIrTwOmsq28SRH2xeinAsTpaADt
:: FKXAdQRwu0XgpvKAQSAOGADi48j/E6BiyBMDXBshzeJyLLYEpG9a1aBm/IBvhfQawhFUHr9ABRjCCYgAquC8B2mZVZC71dJAxc+Q
:: xp33rJ01uFN+HG4Gx8F+L4X3NAYdDCp7E6Se/wxAdzcD6olzvgVECn7q5RR8FGBUVNsZFN6icQWwc5wIDJeWM2vLkbLEGpY5uC2n
:: taPBy/RQwI/SFJHUZ3/8AerIwR60weXHi/M+qsmWs7tTvNdGFcI00MkZyZNbyiKmL9E9W4+GiwAKYV6r3d7VSTgKv7AEwnAzdrce
:: YeaqBJnZdLD1eLcqYlFhrF3EWKYuwDB0e/dFYWRoO7/GGLBb9urZ2OGWgdFaWIJvRZE0Nww7d89CCmSDand2GV5gs4F6/s08Vmrq
:: /jTKwAdpXIGFZh7FRW6KhZG7hqwxtOA9rG9kZuZ4cn23kOAs1HrWqj14sKrgIAAfA3DF4S/XhXlNT0FRWeSRZR59BAmpvA9GyQQp
:: +WhMkQ5GCpVgSKIxFSmOK7gjt8kXluQQHZsi/s3/J/I8Q7xd4RFCB9ceCTZJkE1GeAm/YqbGPJ43UKteaOrLvSu4x0plVkUjEZbZ
:: 9a7KXZW2L2ljWe9isTbcZW0Qs/S8j4YXGZb6/Qps9U2wlJyIrHBr8f5cSKhKEtYtbKa1vjDmgOwiF3T4gOpV4RK+A2RbjwAqJBXg
:: 27ElUzWQmLVWR3zKYZMvLBNE4/ZNvroEXSVIZOw+NHltVX5AoZ65XtHMhXhYla0xu030ZARPqkkuzzOWhpvusXiiImZX7+80mAKb
:: WCrYLo1UnvDfzVLX5rBZC4sK5YmnovgnT1HZwpK8hlmOMTI7KvwyEzEci7ldZCl3/gizYjX+HLQ+icdmqG9rq/B5D/MbKf0AiY2s
:: VnW9oTDZQ5FvLYZchbiqFJg7BMWIydTdKkMzWynhMov2TNi5WV0DfqVdoSq+zC+ilL+p8Xu8gqHfpcIqkHWMJBswsjnizfFSrbsl
:: diAE24AbZjUShRvotmzZUokUb8I3rdyLa+h8r3U0Q80HkjS9HHgtxuw+De16RKtDXRebVseGzz1CRKSbNy9Ecy/YG2LIsq3XAq7n
:: binCvbI9tdjoubvxkKxss+q4BWt2edTSfY5UFiMqKZtkJY/L1VS9SgfUNwtBvYKP+bgh2Iu57/KKynNtkplF/qky4c94Xs/1r9kw
:: cbaZgpYzmG3wCebPxDyZQwPjTk7DANvcoM0YAllWV8V0PuQlpTkiIwoKh2IXVMJqJFACYMn+YVWOfb3Z9QXG3ahGWLKZFatB+TtZ
:: mDzV3uwysus1uKFbJ1TUkupsMpYk7GOz0ex+GpMpNhxE8DYvTJhQbMMmoFtddlvEhwsXWtKmh9nrMIQJDEsJZT2TWHCCwocv+4ah
:: MmRa2Cx5UHpqvYZd5A+BtU21Ba0oLGb7wMqLKLO1SINT3zqP4UxBAKJVuajZPYfNlWIvVdnKIwz5faXEoNCgwIfLSoffVDx8STVQ
:: lpKM+onG/oJ1fIzM1hBmlGSwrSJHQ9OYPxizXt6VrNasoASGMlKjSZJjHckieh1gHF4lTlNAiU2+g8Jgobwv6SM5e+wGwFhAavJX
:: oq/NTV+Z71zo3ymr5Fm8koeY81UeJ9WalBDJkcgsj2SLkpJ6QIjoVk6Pi4z9jQqPV++sjdW7japtlTfEXJ782B9cn/1HH47vtPKa
:: FGNF5lNJdoGX1+oGy7MB5EH4wFW4CChcb8quo6+9/VJcjCN89e0XXK57/HA6rz9Dtwb0o4BHVmcQJWd5PZqdcguP0BPCeQeGe4Ov
:: AFZ7SHIzw4WPMze8FPf+DD0xDnvzpc4/ezQIGThOSKMJvKfczHFnazqXIY6DdaRtaRPtQU97oBXBtc0Pe9ruSjwY1Bu7H/LWFYUQ
:: w+tjnqiEw3Cn0SphNmWO7zra8IMI6vy8rSHZELHJGaWVmfWGddZailYQYnR29F+hCvXPf/zX1iPHPBgyOa4AqRMNRfYKXXbQMfnQ
:: qtDYx06t6uzDFMWmtsSyVj0s/U9obRtCGPqw2q6TRtvGLMMc6dWGfg08BsN36EEEmYQ0w2VClyUNeAxM3AsXr4CVth5zjihc41mA
:: SDiOdNYqA+gc7MR6Yx87b2j2PiFewRGGfjhGiDpZo0dpnwyHjEmsT8PMldxrsL8uXdqDv4oluUzAMOsKyfv9baXc+ECNKwJHThCL
:: aQiul7GD0Ugud9E9GbmTPrFyN9boLHf5AF/kanxQgpgC0Ihds3GCoZqLp6768otrn3kf9dPZFokyQyjZQSx7luqpVQ5FiKYU5ugd
:: eRb/pQELA17zgf5jAkUFhDlVlbpmL6GApEsqDSAdiDsoP+gYLxcKJrWqutK3zS1W27aRutbStalOxQG2vLDsrZZOL2kVVt3gltoF
:: fysHNM3//g/nfuYFif7NGsMFjg3cDPfHTJ2ZDmQg6bqP/TgEuwTD4goPUl+EGOKIaqWCe4ompWOznFEJPr5Nmb9u2mm19Ous7ysB
:: H3LUr8OP4MggX/h85ZNYs3rVjILyh3oUMhrciVOUxe2DNMBAVsX1K+h+msRD2exacWyKLw8N8M1IOB41KjbzsvmlT7/jHjcy3F+s
:: ijvn7Mcb8FN47QDebgTJZJjDBun8AlI5iwvyHx/Q3xJQvXRl3Kta45ROLiGEnk/W8sgoj0Nel/HxnVLknp61V2iGP4IARmoC8kAz
:: h+2cb1mmpgyt+HxVZWjYwvfnqSxTR1eorTlP+eclG0Py5+WSzy7NWIZP4oK9NowB+QB75myTAmzK3AHEQpqJa0CkfYlsG5OYgJsj
:: 0tgCmYdlfpERRcvJTwLz/ffEHGARE/tFFEvnUvPFBb2RcbsKfdvyrYZqFuXclHNmFV8xO8lk6imO4pPqws6Kv8/jIW6ZK3iHrps8
:: fFUHXFUt4JI5D2ygdLB9k6VaeqXtlDwLs1LVHhECoRbEMIJiighyT0gg+dkRT49lwhn2SQKa1goTbIe/rQml/jqJeJ0/gqCiZecN
:: AGJ4iEn1LnBftFJkAKSxFwUsEzQBTw7aQLfo580T5Bd4U6mrNKJhd+AdvL9ffLrg24h+/y54qPL5soFIM3ZmQlAcQ6GEkqfExJDU
:: OP+Jq0NDGmeyfKWBQord+2wdZjX4UvOhvVJsyuzbmnuiXYoujU4C6kzdFDOiWcxkBzkEWkGxrggfdfeEdZZu82GQE/6Wl2QffNuL
:: i7l2FPv1FJRywvYXwK2MLhmjRK6tzaxSb4KqOofAtPoqX/aT+OEmGvOu4NO85C1i8H/kHuvaVbxTtQHwVHog1DG9jk3zpZuFayD4
:: Xgo/C30x15Nsp/blQ7bgK+po9avc5A9xMT4h5hSTVV7pFWjOUhp91pt/qiyzwWAkt8ZctwlbrDYoz06JlNwL8r7rydLfiOFoD49z
:: H6SHFXL+RODAVBa30nMwkzd1cYcvKmcF7tEMmnAdyJLVbvMUaiGTlUck9Y3t4fK5qZTxxK3H30DDyWrCFzuXaiO8KgSDpMyvKQnz
:: SImdMhHCE9kMofwEqaNZLFUaNtkiO/FkOpf9LsNau+7WIz9zJc9WzhzwskwdguKX745tfHFM2qk/n3192S2gAxqzs5gMxa79tSxt
:: IUmLgAg2f/zGF3q0dDbclsXvj4awsNPwlSRRmazVmCV9ZIe/6EyGHpaDs41T6wT7OoGBQEWKtxtBO/EfVWnyX3D9P1BLAwQUAAAA
:: CABVsIddsPELhmQPAACXOQAAEQAAAHRlc3RzL3Rlc3RfYXBpLnB5zRtpc9s29rt/BYaZ2ZBdizrcpN207qxqKYlaR3ZtJ9uu48FA
:: IiQhpkiGAB27Hv/3fQ/gLepwkna209YUBTy8+8KTZVnny/CaE8WlIsxPYtI/HREeeC0VtuAPsSeJShZkxqRikSD/JAuloltYH0dM
:: smD+AwlVuGRKSOKJlrwWEfkgrhmZcD9ZOu7e3i/MZ8E1C4jHYkFmoe/xmEge3/C4/YKQ6E4twoC0liQJhNJoeEJOQ/iatKTGS+5Z
:: lrW3J5ZRGCti/vhi4iZK+NnbDzIMsmd5J7NHxZfRTPg8+5ydsTeLwyWJmFoAoBQkOYWPe3uw28UvXBEAlsru7BOpYhu/tClFYJQ6
:: bsxl6N9w24G1MQ+UvOxeOc7e3uv+OR0MT8/JIXDTt6vIujMReFRGfGovHWBFTJZEBMS2Uu5a+8TS7MWHZeIrAcCVhXD3/p2h7iKP
:: 3wY+l9LOToPlKYi23t82XG3lMIw4CqlZzt7UZ1KSfiRe+uGnCwBs5yfgpyMmufNij8A/Hp+BwNTbyJbcn6Uv8Z+Ub9MwmIn5Xv4a
:: V7lqGQEPMv4DSFzL4ruBiPlUhfGd7eQbzFrN4WyvG7Ald6ogaRiLOSy8v35B5lwxBWIxZ++Ta8PPa8PPwc/0tH/xGtk4fDcaDMdH
:: QzoYneHn45NX59lz/+zo9ehd/tXp2cnRxcnZaPyKHp2MX45e5UD+ODk+oe+GZ6OXf9DhuP/z8XBgOQ85dgYJNz0VyQaC2sRSrjex
:: 6qvKCBVL+Y3weDDlK8szfIulfjiXK8tKpBQrWTxdiJtVmM2EFvuiOEQRiWBO0x1oXitgGrgCMF4yX/JCGbShpcrponZNfQH2kumO
:: VjX9pq5VSyaCmk6ZrXS6hGOKjTaudFkUOU2rYWl1r0spPPCYUru2gXlL0B7QL+v3Vh+fWxfgGgPrRc7kwZvRmF6c/DocP1S3grei
:: Cy9ONxu8Wu94LEVY2n82/O3t6Gw4oEfHo+H4Anl3PjoBWLmZKc7iQfgpeIylVSi7FQoIG4cB3yfF/wtCtZHskxu0k8KoXAGGKu3S
:: gQZ6zcZgn7Ni5XA+Z0ESATdzMijoqDBE7JNIeIfWxdm40+l0rdIRcVU0bhSCD7La6MRYohZt4KmY3YH5ofId3lvox8QU3BkQKzzg
:: KgB+2CcLziCiyMOyHOqClejJhx8T5tuxC6qoEgma7QF3eh3w7zEo5q0qNsVcJXEAouwDHsCfPyG8aTnOrJ9BQBCZ7mNtErZz+VSh
:: jjy9egBEv/mmjERJrJTfoKIafiBx+4SruwjO58IDDi0ghh5exAkvsQfdptQKpb+G023r1v0QzeGgifX+djZ7f+t9P2PX/EPE8aUl
:: lmzO2/qT80DEzMAlHOxRa0EOegmCBchIgesly0ja9xaiA2ekaFkxZ1KTnL1ItUwTYtgPqD+s8GyNQCVEK2BhW2+XgKzHFAOZIiYA
:: Cv+AKDXJh/r/hVyRXU7K7bKhSEVnie/TGYSvurk8IaMBUcJj1xjyPDZTLIa0QoU+u16vGl+kjNb45HRordPHqtJ92/nWKYwY4Wem
:: kBpOwdaPsmYlEPhqPP2YAC/gAdnayLQGglHXbIDNIMOzpmGMMZmyQH7isUWCUKF7+CgvO1clPJ+QY0SOzGET+6u5mfmLXRn6rwqi
:: PRJxDF+gZJBa/kQ+sTgAW0PlI14S+ZCgqlQ/PLEQKgnQvfHWAS4GjQHfzxTfQltq1MacrdfD/oBevD0boyUyy7m02FR7jSv4jOdb
:: 6wWxEziN9xTQsq6cx2HWHw/oeNg/oy/7R0OEN0F4iBOwCFmYBArR7DmrvrkK6vx02P8V0gYEMrU2oGHHZfrhgxEXoL4PbiznMMK5
:: GJ5BVO1fYEpVEuJisj48ZJoPmhGrCWfqEZpv8FtMKvIpECphEHO5HQWZTJZCFZpsbEiCCt9bXVTkvvXw8Fjs4ORLi9+yJc3YBji+
:: 7I+OrW2bMkIANao9Ou48G4LYgL/0P/2zMUjv3KoYy4DJxSRksQfxDePFREg0b7acCH8fucAhGePBXPwpdB2nXRRJoKqb51CMX1/r
:: qnRmVTj/ikXr77bzpA54VoVssuf2vTnjstW9unwqPBOWm46rJwGNuWPFb+mDSo5KtlMf1dYsaj7n0e5xu2rXHF+3XiRlEaQaKtOU
:: nuaaXg+ZDVEodcK9stYJb4uQUwI2ixkCC7gEsxId/tV67s+agLfvAZGHdtmPpPaX5y1W8kGsRI+aUP5aH1NzMvipbJ4ppg0eETF3
:: 6gKcMtBvn2ZM+yTUIgWxuyQPLGeX7Dsj3RzZxNsxZAjwybvT9QR6Kqvu5B6TgW9cnGqMVXKFR32on491EV7aaVTja6hnUehqDvgc
:: lT6AEsGWmmBpqqf0QEi0wfPWUpgrcnhIGti+QmB+xA4Urt/apFj7jXJy/hafrdMaFtzZHAKZLhlMNNJcGf7ef0MLCnUSCusyvPWa
:: BszNE7LeIOWs8XFF24ImEdQZHBJbj+qmYhBAnss9ChkunTHhr9YNuu4n00RCU1P8CRkAv+N07iOniVqAp19AA5P8g+RuAdLIJQ8T
:: 6LBBw8wXpSprxcISZVfq60pgyXFvGdyt/cra1ATzY2l6LDgEWO9hwvG8g5lMhqNJQQrs4WPH/a4HyUgF7qpYi++/vg2XsIMAUEIO
:: lBWx2wnIeh4AlOedSm5jOjEkinkLdYhMF3x6jc1DSXymm81pSyXbEiWTtRZRyKidymh7EAB4u5C9WmQhiisKrU1lMDqHrt14eAQp
:: XeaFoEUtfJ+YbBTKOkmOTt6cHg9xiY31HGaPzsYQMRi+Oen2Dr79O6N92tbyJvkbDzrlxmjTDbbEDonRtkOrTHs5mP1/peo576uJ
:: 9plOpVNJwkYQLeAN7otBm77saA5BK573Cuqk2tAqa3Yfm5LS7URJtU1pn/fq3pffRn4olHa2IojQLBlcKKTNs1VPe86nSSzUXYYh
:: Gqks94EXa3UPdvhqsSk0LtwUqtl1i1xR2JPFMNQKI9MvgdTLCkIZiNnsUcBmMVxOVKBAR/+PqrDPfzsW0EsXwQ3zwYxK6QH2pmL+
:: QUcignkcZPGd9afXWrJf0lR5+gMZnJ2ckgvs1ecJzA+t1m5tlgomgHM5UuyQfXZLPH6ib3uIihmcJJmfR3WCAsrZk6+fMA86EU1W
:: 0BBR683GypJq47GpBWq5bhv+hXuaY6ux8WndQl/KWRNIdadklxBqSKqXc9Xw9RK6u9COC1q/nA5fEWgAhQxuZLk7d8nrizfHbTmN
:: RQThjd3hN04z38Ry/jcxrtK0auJbb5Vvpufb3OT+0dD3E/PxIrbr/JgS/NNKt/sryALYtFkYo9SUTdyAduEd2LdxAs2MZ8EXRiWK
:: Ka0KKV0TnTYTBJAaCCojCMh/hbD538ciBsdu5vQROOs49CFbYzEU0Bgc4ApeRBE4TH2faCofYiqGolr7kpL2Z+a9v+104L/vUrjv
:: A0znH1HYTjckxfzmL+2OAXidZZVqPyAoJYRoOurxOoZAHS5hoOGG66kGSaFnTnUqg/jrOB6E6aUAnQCoa6/hZvIJeXV02hoMKxFO
:: Z6/POiS/miD2M2IOTO+1bkm34xhhjgaSdF23WwqCyGjq8e39qI+ytOzRNySwdztrfR7Y+hiI8886G6pdGPfokh8PycdLSzcA4BFo
:: 2nzFomvaj+a2BY+omAEytt8fbeFswcMOcLGXnqjCSExJfw4Mwb8jAmrwKgznPoeaKEwKRxVTxsSX3sTq4uHZ8+++tz7jQhYRaLqU
:: 1e+rF7NrNmeVoW4TgBVo4rURrGeA9RlQFfNpoUtXVX3QCmV4ufHiuAx70+VxScVXJfQIHYfNOys5rt1Byzt1PUetK2sywqlmwzqI
:: pJfE4M2T5RJmgYi+epIgGv8Oy9Q0tKIlKOjOkNzplPBJJl8Usuqhajf2SKziU6R3UIXSfuhjjcBzVQkDzADiikPWOYSk0NHAAhji
:: ZEyXAijC8t8kUzdmomTH6ZDtBdT2ezIMKR8TmNnyajggzZvHWioK8MYQQtLdqwlTTutX8UW6kfGw0cTT42qZSO95Be2TVBYkHSaa
:: JML3mpDHruBuSXaFiqYe3waKirRaBLNQp2A1qcDqjtt1O9a6Rl/jfFK2Z7feHxLbwLaGDaj6jSy09g3PciebGkZ13uA8bW5NweuY
:: ShnZbCiB8UoZrkpix8sP3V16hNAaboPWcLfu+RGhy9pbjExfLoWMhHUaXPTFIaSUlQoHCHV6l84H7uhOnkCWVmorlrMSO63wS9Gw
:: u70JUBkw6NaHHqJui3etynDUtjvaz+30davDIy4pZhKayCy1qVlvhzvTMpk9oOzN2+OLEXCRng5P4I8mtrdKbAmlA2B8dl/ShNGB
:: Q1pkCZcWZHxyAbO+JJVsyS4OtltFBdGDFXkcfLY81lddR9BIixmZ+0JNF5VS66BaEeq+PShyq0w9KrK5PUrv/2FswUwXCy4rI48w
:: KmgmgzMt3Ce5pPZL93TVAUiAr0sjYF0a6mpmRHFQ3AbgzmqXrpQ0ZXBcGM+EcXYbcqyZlUVE+FKjeI/jjFYVEBZuWDde6nYL9nik
:: je/MsDM+IVU5eLwwo5gx28CM0APoh1aiZq3vIdJLmB5SGp7t4JUlPrq6qradq83YQ26oNzrkJyhpNpOK+SGIoPk+FKWAiMMCjbcG
:: WoXHb+CmLm5meCZlXLGd6fr2UUNz5344sa1vdF/JqTA/VxwzKlmWQ0n7vnVJ3xiUSVULJ9guuYrC1mDttoZ9Npr9yKkR3NZQK+nX
:: 1VJpEsLd6aH5ZluWh2svs2lxr3EgrGF+RaX7yjMxepzhvsnKSskYHlSVcnl6vU0q6FDzi5H6iEhJ0HYOD0fXS8i4U3kDmp8ZnbMb
:: hKwtTtN838y+N4EB8NragI5tOGywzHV5U8HD7JwtS3vblqa1SObsdltdyj2L5Tv71pWJ8g2M179rgIeZpU1Q891vZPw6c6+Ay39R
:: AR/QWdS8wFpo+vcL9jZ/vx2rtXBW3FgJVsnppGIidh75HXP9mwrE3OsCUnOO/HfwjvSO4LzRDV+r6ZvIKqJgA3EGLgV09Ux61ODg
:: tS7kvytY0+WsOItNvc6HrRqMilZCa7vK93bYUDWQXVaXDKSyvDKZlDNOrmGc3Ma4nW7aHzb56xSLwj8flJ0yhMoMR74GR74Nxx1a
:: 2A+bethN+FVvjGHMI8ttTVWIv6iT2E5dYDhfwo06tD6zJZWI0/uikLw1huojmoIoXm3sQcJFKf6kjVI93kQp/mgJL3Y0xPyXd/jW
:: dvb+B1BLAwQUAAAACABVsIdd/0Y/0tsGAABuEwAAGgAAAHRlc3RzL3Rlc3Rfc2VydmVyX2xvZ2ljLnB5pVjfc9o4EH7nr9CoL6ZD
:: KJDezA0zeaDBaeglQIG0N0MzGmELouJfseQQJpP//XZlDLYhJOnxkNjS6tPut6vdlSmlN4HURAuliRcu5JITJeIHERPNg4iTC650
:: Z9hrk6WYyd98yQMyE7GWwWLJdY1EIpAelzyoERemxt+vpBb1SuUb93iAwi6PJZmHnguIKfCnNiHRWt+FATnxSQK7m81dqZwQ9z1R
:: RhtVoZRWKtKPwlgTtVbZoxZ+NJee2L5Lf/ucoVXmceiTiOs7T87IZnIIr5UKINVxoi4D0EdbjRpROrZw0mIMgRmr1mOhQu9BWFWQ
:: jUWg1bR5W61u1XHCYC4XhHwgQXjP28T+3Ghlc+7s8HgUetJZH54Du+VcgvHF2cr3G3s86Q36Y3JGphUCvycqXdomzRqh9wlYKsMA
:: Xul9k8JIGOG7goEn2sFhjqNf8GlGn+HRCeNYOJrxQK1EjOMdGM8Dt8rArT8E/oLAt5VKxfG4UmRorJ8AsJU5qY5v51yJatto4Iq5
:: 8TxTAvgQTIvYlwGHISZ9X7gSHr21pYQ336wwq4CalNq6KxzpCoue21dXbHg56NugZaO6FcWVdVAG3G7fJ9yz3CnljrH0tpaBdM6R
:: cDaxR9e9fmdiH1+e6QgYTK8jgUD5/Y+vXvE4gJOkmBMmgca1oG2Ri60Id5zETzzggIGs9Jgnfan32Gju03Fpd7pscjPqIxs14vPH
:: LerZ6U5Bt3VgaaffZX27M2IXnXNk020e0vpFyNN9yPHQ7vzT639FsNZ7wPYInKIyO/8hWvYGr9OiP392Rv2yj3Hs9piHTv9nfJy+
:: ECAjG0iY2F2jAXAxpmW3y2AesjDw1gyS8kK4b4h646tRpze2u8Bt68/C/nzQn/T6N/Z747ZVNiAJlkG4Sm1mUmUeLduxh16OlsG1
:: PbkEiiAKf5rT/LLuSGZZjSyVKQZJXkab/MSWYi+PzMOY3BMZZKC7lTDDHE9CFbC2+Ti3sGRGP9S9wConxBq5L6sG5S4+wAhUnp1v
:: UUZsMNRu9xqk4WaavSGaWlkeB+0dL3EFmnd2wT3IrC8TDftMqUp8n8drejvdKrx1afMdi1M9IxE7wBJfmCj/q1E/nHtLDKW1BQwx
:: oBtbmSs0lx5gN3InFCTQtrfwU2JjEievkIFiB7Zv5qjZaHprSt9b0HIMreIwWBTPy6Yy/tjU/m+JuxBvK5C/UbQcODMQBGaeKLhB
:: meKNTYJ+gAfI+tTjkQ6jzYsjPI9E0IKJzcAsDJf4+HzIKiTPylqUerp5scg+ffyI25eRm8/VgzSZ2DyOiHCHFx/U5vrmatIbXtls
:: aA/gX0GlLR+t53cg9geANRoP+oexGu/Bsv+djDpsfD6y7SLc1ilvZErdhYnnMvO+LlZ2E+G7qOrOXg0lJfRNdDAhaz+CSMoabViL
:: XSoEclfiOQjjtbVTNpU17XO2th5wv3zaGCS7BQhaaetc735hw87kskay986kw7q90W5ZURD1gZ0+QUSjOe6M7gluEFLJ3ax6YNjv
:: 7wCgo9fSkRGHtr4O03RPtr6K4RoDDeijtvLiTLo1tK0mHrkPh9kVvwJX+GGzdfq51oWH2tfz4a+gtgwhSBa1X5jVRABykOfPaKLn
:: J3/n8oY7gzuI1MydWcfKLUiZSwLL681AVStTt2qSdS5F8LgLtbfs2leYB4J2ntqLh7rjCR4kkbVXxoRS2Nx4ci6cNUhBOnaBKIwZ
:: DdWAQTMPCh8p/D0FFaEPGQNtXYiCoRbt2tcD5JdWC8w5scBWeLO7RZW5AGnIYvBvuwYLZYjXFrqSAVZIvCzW8Y9VJSek2WgcZx61
:: yQycrRnAC9gLd4E+JJuAexOWBNDgOBj27jnCoK3IWwd4mutEGSzsaH7YWVeIvw/kEtyqZ2A15kYJ5MdQpMRSyZc39UBb2BiA0S3Q
:: Nj1sGVNWkYpWo5oLo7TYOqac5Mxskw3PxTOB4znKadospY7fTAtYVuiY4EdhBwEquYxrkAFFoWOEXjG0QBOarjYtc5sUawM1F0Sp
:: 1zgztn/YIzO66QvbZNt0C7qrZ0Jiz2zOHBKUagel2jnutLmEaE5lN7aDKeCs1OkAulu+kpBlchgjLoE7y350hGkcSj3jIVXQzyX2
:: 8JvGEr6z4OcT8HX+DCSRi2cglUxrhGNuGhbohffQQf+iN7o294EnanoPc4V/fn4lUKXaHlsT1tCETWladFguSnf4hUAdCags+GVo
:: wVdctY3exOM+h9Pn8iU8LiTxYfoOPxLBM353CvKGxYjwUhp4KYWk+eP4IXuD3fksa6WWQ0HVebtH9tieoM0VOSeMYUVgjJydEcqY
:: z2XAGE1dva2+OGpVK/8BUEsDBBQAAAAIAFWwh11aLi1G5gYAAK4RAAAeAAAAZGF0YS9xdWVzdGlvbnMvR0NQLUFBSS0wMS5qc29u
:: pVjbbhs3EH3PVwz8EhuVYrv3y0OhOomr1EkMy0mLFoVB7XJ3Ce2SW5IrZVv033uGpCRrI0OB+xDYlniZmTPnzGH+eEL0D/4RHan8
:: 6Hs6PzsfxT//6qTzymh8ePRrJTy1VjXCqrqnXOEbXXbKVdKR0DQppfYqo8mUXO+8bKiwpiFBDstqOfad1XR19RpnmKb1Yytda7ST
:: JNq2Vpnge348Sheblv90uDcGho8mHMTU4665qpXvyRsSnTfaNKZziKithR6R0kuzkCQ/eGm1qLHK1O50cj11IzJzJ+1Skul8ZhqJ
:: T4TOSWGl8Igjs8Y5arraq7aWhBxah/0rYXOkURpRp/AQzU8xGuocZ0+1sKW0lBntcTOtlM7NCj98hbtwSx/j2O6/SPtRRjGvcQYK
:: 1nIcncXNokFJdLld/jwtNxqJroxdODJFgTVIRlNtMmR6MXtPhcJZR2HXv6mUmbFWZv5OaLeSls+Z8ILw9S7qn+9BfarJV5Ju5CTz
:: dHwjhTMakdFnhA/wywkJxh0hmHZEK+6RCoBK7Ug1jcwVKouQRYEih5Mak8uaZKMYyVCV06LTGd9HyKI+2AK31U7LnNoObdcw4jLr
:: PFcSC/jcAG4hZb796KlLPRC20lxkC26jbVyFiVFqRtFusuVWGGB/u9mDzBqlBV99P+U1+Dgl5zP4WPQ8umvQBXwS2sii85ynRugO
:: Zeix1luh9Da4QTfwtkglUo77KEOfyjyyrpGNsf1jG+GLvfRXWUWXxoDLdFGbLmfCeRSs4TCWKkf+CB7tkKfCVCZIBB1fAm6tTkZR
:: I+iFLtG4I7qZXFJpTae5PpGLcinqLoLDUGC1tNAcVokkL/egdwd75b204CMkaQBejP/5m9kAivj5SyaRN1YOKh6/nXJMILpGLR9b
:: 4C/3FlhqQhFVGVoOihqZxX1EsYJMsJ4c2qrOqTcdt00S2zulnbdd5JGTrbCxC0M3xO6SzuHEw0W7NYSooEqQdoImOSg9B2JNDdDm
:: shJLZSwEB0VwoUd9UlInCglhth0LWlZLYRHBOpjUmWCrRZ/jzxCV0m3nB+jM4vi4l5Gjed8KiDOkf1cYA2zv7ucHFdHa+KDFgT+g
:: 8gDIfRckIaYdMeKrHgnxVw9zKGCJ89v1JMNNZuW2kEOSovYE4RnP+zH/ZKXH2MJo+hBmXWgTkCSX864sg8QIh8Ewl6CODBIb6Fco
:: noMi+zTK3FZKL3jbaZihmiVlK4RMbDqWz8pno3Uefr1h3uWl9CcDMH+X1ozRslCpBtlR10Ko9mD46vrFZUgPGum4XgPIvGD2W1ki
:: +0b4rPof2Hz9EP3uUSurjGHZoVqVFQ+vqGm1grlImb+sBRhilvhSUCVBC/y2W6uamwzSiAXBV0QgA8oHkXgJbCtcPi6sRKQ6A7Mw
:: UIJWZrjaqSIJYWKf4t4Ic26Mbm65SMnErCqJjkCTwaj4cBJvyEyYNx7ZDUB7I5HUD9yX6YAwmlhteBoFs8Nbd6dSgPFtMChcy6AM
:: of+Y9i6zHM8A1VB0rvZKxLZfs/DV7O0btmksDo8E+ZuHPKxi47GQqKZyC9goKtVyrbgbP5mYCDFYixx4wCYn2cWgGRt/hyp+uIuV
:: AmiRCGgVMPCwo9XgJ86MuCXRCTexknVsniGoWqxEvwOeh8vVAUI3AG+CJJrAFsAjg5YhyenkdVDwoQe9MHrJGh9XXffIiI/NOSC6
:: AewDyK7YI2Plz7e31zMM6Mz2IbPHwvTtftO51kJkwXa3QO8me5kbaPzTXEbbxa+Q7RLYUn5hJJo8xUwQh98U70KNoTu5ynzoPk7/
:: FCMQqDSClQY3sh3JrMJtENM54wKd2tALjoFQa782ehxF4mgPCQjzEwe4XuNbp/4OVjA8f4boXQ1OsQDbNPy8UTCruUCEAjzkaYis
:: 8yGcN12cC7wdz4iNRTw/OyO2yfComngg1/VHjvIGpjEyAbyX1rL+4PZ6Q2K8osJYfPQL47tPM5a453T2/Jeh0+HIrcmTyWFAOg0N
:: BDFFljEa6NgkzUGa4Eo2BhAPgfC2Sk4lvA8S2Q42SIrtEnzDQRzYcRk+GqNDhTphq1GoEqfnIaqHXOeVLAXYey0A6zndvJjdcqZ7
:: LegM9pOn5W+vr3bXRCMKSPHUSUYaDsuqZMdA8Edic362F5ue5RIDrGlN1B4MGWM9y3V4K/GrNr25c5i08B8B0ySeySdkGIle3oE5
:: CxlYoJzr5J2VsFr5ycHqhzcDPy3ik6jnE6wcswNiRwRtxoTl60LHuh92ooXMO6b2khfkXXw6oGI8kmVRoDJD/k3v7W7EQrrEIMfd
:: aHdG5foNn+ybW6i2DfTpwD6WrjAmPn7Eb9/83IUuq2QjPpFST/588h9QSwMEFAAAAAgAVbCHXYDCopoZBwAAOhIAAB4AAABkYXRh
:: L3F1ZXN0aW9ucy9HQ1AtQUFJLTAyLmpzb26tWNtOJEcSfZ+vSPECyPRw8XXXGq0wMDPsMkzLg3dlWSuUnRXdle6qzHJeaErW/vue
:: iKxuoAaMhfzAQHdlZUaec+JExPzySqnf8aPUlq22/q4ODw/3ysffMsVkvcOXW+/9SlWeonpHrXVWvc3O8DN1opvGuoVa+bBUVQ78
:: t3bqeHquDB79Y2vYzHe8PGKvchi+OuaNf/ZZdTrGzY6nZBodtKxWO//89PFSfTI1tXr3+/XhgVIOeKpVTCEbfKBKzYf3r/lY5XRL
:: 6gulwyK35FJUq5ocXkjeN8pG5YgqqvYQaqV6n4MyviJFt2Rywi1tGuJGmD9wmMPJlQ1kUtPfrdRhZlPQoVfTPtUAxLposdU77xcN
:: bUcVKdxQQAAWj3Mqp+muU0vnV0Dr7qATPug84Xq/ZZwT1dw6mqTsGNNUk2oRY6NWZBc1bjT3QRG27nGZFQN+t9PpsJN3CHWN1jwQ
:: TfBSqz7osKz8ym3J+v8NDBkf+HLX2sUVBd7hmBfI44cCOXpEIP+pdWJgOc4uh85HUn6O26fE4eM6HQil69a2dJ36jt5sA4TGGmF6
:: /9fo3bZgBJI2i6MQD0gH5p9V07sM6bhE9AAysADkO4BvvGMEIgvHCpHJ48CKGOpKsdr2p32FLaxRw+mMc6DG6llDimHDu6RbqDbE
:: B/yJUM6cCX2X1ue/v7qaYmXfeF2NmD7xbYeb8h7KtnrBsnMIh4MYUXlqI07nhbGPiVoWmShfQHghi18+yiKyZBWsxP9IRgKpaIIt
:: 6AsyyHWE7hIw5tyKe8g0KKH1EXLABf0NlSeTSA0Vz9DG5KBN/yydJw3p8PBMaEoOYHAlmdmV9kp6A7wM2dmkbpCYTaLgEPUNP+c8
:: p1ttEtMGb8AzFgNQ1AA97pPLbRxReUH6hnG4e+NBJLNGuyWfGfUNx7IkF0cU/yTkFkEYdTRpkA3YZm1V4lJRNXZJan64p+ZHI96n
:: uWTP1wcqO2hQJ4h0Ew7rZXAARuKlOvjqUR1YUz/p9ZxUTL6heM+XgISpveS9k9wXK4AAYIdVEYeCimoAkGqWjUQm6neqa8CDSnSb
:: nhXFOpwhmhOktC0xvdk+vvx5e8TiHy2//Hh5tj3iDOnVEeJEUXlz9PpgxEjy3fXyzeFLsf76qZwbVbY2N8l28JuNVLiqCeEoergG
:: HvFKtcNqaBrA/2AlVuwOmRhRdZpKyJBEVSHD3Vq2smehPitVTl62rqKO8A+2kMQrEe2Ud/F3LzwO4exKxpXrKC7IghHbesWMb4r1
:: 2ur5xcRGsSBWyIjD84Xzgco+cirdGuqKCTQ6cqGjEY1XdUDLApmVpYz1QyZ/BAM4U/aAE3CNLhY3D76F90MCpn4pz9/8QYXUaoYv
:: kRlwI2uoWFdBSpqngm5pMDgeCgE+u0OvF6/31PbHUCGBzk+V8wk5mF21vatm2ogTbUh+ltkfB2budVB74I+Lo1jmcKqfcftScAG7
:: n9MW7x0KbvgiBpaPN1Ea4lIewpOD1AouI3Y+lPwRxSdBx1qWYyfLZN91B+wi8Jqxu67vAIjaLvWl1h4dHGxaLf2EzkZKOLuVbmWe
:: Ia9KJz3TfLEkmIIkbvKgZQOIODTdxDXU4nsvlci3j0qkX+drRDWxwsQ9v5dKoTPO5gZFqgGDe20rxjuRQ+PCHy4/XkFkiD5HXmPn
:: CvywqeHDrJfYLy4+gKC12tZ98rO6mSI5kHjW/TrUclPcBd3UcrOvtDHc1JdhwIvnc6BoEs5Pvx/eVpAJ1MDxCbBgsKSeNMz4hffl
:: AMdlQVoeut9ElRp98SGy7jgbhh4PlXwGsEZiuTdIsBZntipNIJuRpQafuBhv8Py8l7Zo7AjKwAg0/Um11HrU3Ryh/Jcq4LsnC++/
:: KeDO6vhczUkqEVufX8VNt8UKHEaQe9QOE4iMMlYSw0ZfmoYICc/8raQhaxwPddNH2BG+QMrXz/divOvZxpWk4xilcONzpU4vP42g
:: n+bZ/qc8G0FaVh8H4PhSAP/2xKDKPoQxC15UZTO0ZopdqYaAhklwDWTNSWDYXRjTw4ODL9iAKHTBxtJhxmehOe2hHWukBsLIg0VT
:: tj+33ICWEaw0q93kXzxI0I1el9AyYUTVDfnBmcNBDVrnJmrINE4k2BPiK9lV2r5OsnFEw2kuxkn3ekN0rnc9fFqh7Hw2jHAFTJuI
:: 5JDp5TsuhAQrqn2Kjw4l9BeOJEcHT7VHgykWUmU6hnO9z612E+smgHdy4X2ndt6fX13sypRnpZDhtgiugxnOuYEYiupdlf1T/0Xx
:: FilSY+aeYJ5BzUadxH24X7B8fV2urGJG4moZ2rUzKBNcPFycY90e4EfrL7NE8FUBSSplqPDQs9mVvghGx0MLyn+rbTMeSN7KJKqr
:: iYhqRaWZbrxf5m7sd7wW3uzKJDoaToS/S76D+MSCyrwrRP5J8l7999X/AVBLAwQUAAAACABVsIddSnBqCjQGAABzEAAAHgAAAGRh
:: dGEvcXVlc3Rpb25zL0dDUC1BQUktMDMuanNvbp1X224bNxB9z1cM/JIEkKom6T0oCl9Sx43TOnEuD0EgULujXcJcckNypahF/71n
:: yJUlr52o0IMtLXc4HJ4zc2b04R7RP/gjOtDlwS/06PGjUX781HGI2lksHryvVSQd6NS5yvD9QIcV20gnvGDj2ka+v9CRHhyevHj4
:: 20HvwLWyPWB/PgBLh+Ls0JJr2Y6D63zBIypcyeO59iHSxSrWzk7+UAtFc68aXjp/RXPnadZpU2pbjYgXynQqpu/KluR8USNSn5Yo
:: 4J/h9KLpTNRjlSI9PKOwCpGbQBJWo//mMvk95UZbnezfsY/8Gab9BRDvUYqXPBsld1GGLl+dU6mimqnAxLbSljfmx9m8Vr5cKs90
:: evGWSq8X7NNZ77Ut3TJs7E+yfYjwXtDzNy/PCSG2Jl/F6JlXfnWQrP/tQS2c91zEqbJhyT7tF4P0+iaPj+/kURf15qLUKAt8SvKd
:: BShMhmOgleuo5Na4FYHPEZ0rW5161dYjYE1FF6JreqYooRtoqWN97SwUyiR2AocgGZB5AkMFlnemxya6nGTPEsj0AAg27M2KXrMK
:: zgpC+dXDAV/HxnUl/a4N7u38kJ789rJV1gK/m1T075BPZWfwdk/kn9yB/JnNYC77Soo1k3fIVDcHOnRumnRblJa2SOaukI20CGAi
:: FF4nrHZCt7216jS2pnNU73nGtVpo5yd+jeDTbffIPWMCKWqRuzZOCuc8Sk4BxOwCwTOsHDYZrlRk+R5r3CZ0s1xoAyqOHPJCKkFX
:: FlSUhMv3uTagZTsOOHQWRKe610aSCagsnC54WDzbN5Y4JMq0F5FlNs9dhSSp9uXyuzu4fO6WVLpUJxWKW/gDtz1GCXBErWMKomUv
:: iUsqxRikguDKr65FJOzWyxgVqravuHlns6sRHUET41gLJc7g+S+o6uHF2foRR708vshPmalNKuRFo8OQsWelznfohbGBOBuwYKFE
:: tGRd1Sh3VHqnjFkNOHwO3RMxpwxrSmUkIR1fXg5oewvxxOVrECZ6IcRvrHMRIusQ7L60ff+VEqxBXwHOVEJBjm3hVOBquihZDc7G
:: vXZRgJhLjOlFUHNGbqnCuwAMO293s/dOK3qDc46dhayhR8qh0yI/fZP8DgXsCEh7nXpAZdwMXWehvFYzw4nHCcdi0qoQluWAAGwU
:: yUt9kAvPCdTcV1DMV/pW+WCDB0DKp8OE9j7LNMLzLTygdbFkn1x2XzJ++MpEIWe2nW9dSFIIgkSo1om95Nmk5AW9PaMHqryS54dU
:: dumG5Wb42EnCmVxHShDVahz6E7Qu5BGipz9hFrkdz1Zj+cSYIZ1tlHMEO6SichYUNRoi912tL3o43wY39yHXtDqJ12v0zFxDoODu
:: USDx91I6qGw4+fMSxADhcsjYazTm1EfpSFevREn2ZeXHL84HImYyeM0NKiVfkD9z0QEzFM1cf0ZBiHQIYdfKL5qNyp9LxigL3ccn
:: GMQV2O/k55IRBdqCMod3dJEL5YE/D98lyM6dawfrGSeQ43JP3Regn+7WkOF8IiqMO45yd9QCkXVj0cEJ8EtfUH0WQ2BYD5GgcDVD
:: QRIqbI7ERGVLq1fbo/B1R9kJ3kXvDZkF7cagpst+Sks65hfomyRc9nPa5gLHW2E9HR4OZwFrGEdh3E99xlW6GNHx2eT4ZHRryN6a
:: xIHWgMPrIGUcuG7vMNZplHunk9ymdjMsC4kGgo2kSoV4ozUN6+NNzau1MSYNnNT/aMl9Zd9c+PlLElarFl03ZPJvDAJB5Nd1se3i
:: 9IpXv96H0rICRNPQNQ3a6f3dshWFU8kY7G1hgYlLeogkWQc+5GeD9GE0pgVqEqLt1kN37iwfbh/6MeEO8ZHJiVWzHuGxFY/lgLaz
:: mIa92E+S666ImQ99Ztj/YdxCmmO2lUkE9xbHIZYAYsAUrHNZ9PYZKjEHjC8vnuDmZt/+/+TbL4qbADZTxRXGAMlG3VNmROtkosP5
:: bAERaqbqMNAgQUX6TR4j808gNETJWS/TEKZqWPOkV75+YJLUXjeOnTRnD9O0c7qOb5S19NZqb5yniIHtjcUBk85Ol6npTJES+Pmb
:: anBAYPhkpr1/tEUwg/rUVQWJGHBX6TiFdmGMaRpoToLy/1F17+O9/wBQSwMEFAAAAAgAVbCHXTpPt0eVBwAArBIAAB4AAABkYXRh
:: L3F1ZXN0aW9ucy9HQ1AtQUFJLTA0Lmpzb26dWNtu20YQfc9XDAwUsVArdpqmV7SFL4Hj1kFcy2nQFoWxIofiVstddncpRS0C9B/6
:: h/2SnlmSkk0rcOGHOBIvczszZ87q10dEf+Ef0Y7Od76ip8+e7rVf/2g4RO0sLu787BqyzDkpS2rGNlJYhcgVxVJF8hxY+azkQM9I
:: 25xrxh88lKuoKLjGZ7i1e6RnPzbsV3v0vfZqj97ylCbpxREFXTUmKsuuCWZFUy6cZzixEVb1n9rOyFmGp9r5+ITeljorySWf0SsJ
:: k2oVI3tLhY4BBkL8bqfLxNXyQEAibaa4dChZXSivjGFDhbJj10Ta5SezJ3vUXz+UTEdUOGPcEslPV6Ro0sfEvi1F5wVGj8ToJHqd
:: ReQQELThcSw9qxxvB0ZFbdTKUA2LuLt581jePLOFtjoynTtXJ9+01LEk64jf6UiZs7lOiKzfO5H3XinbwGjm6tW4VoAF2ccls6Wp
:: d8uAOKOahp30zvuuJJnznrN4rWxYshcrh/JAun27HT7Z0g5t+fuC66o2XCHcQIhe0FgAOjbFuPMi6CxLBqCKTtnKI64rHuVeFXgx
:: cznvT348R4OhyejYI9Gse8TzQvNSjFOD+hlSde3dgvN7AZZC0n5nbXzJqC+q0ce9O6gzh0wZFfmbK98w2q3zg9Ii2kq9u+6yg6fR
:: EPQW61C6SGgMh8xt5HeRYKCq4wDoSVSSnXFu3tSU61Qh5VcDXI+8U3kGQKlupvuhmVJ0tc4eCuSzLUCeIUmSydPjttbHzvlcWwFo
:: /xIjIU2OKUPmWWw871HplpQ7jDOGgLxDvh2OnOmcAbN0RqjxTRmN0BF2Z7oEtAYvKmqkJz2nQO7F8GgFShGDUUiAlZjvbT4OZFXF
:: qWlywOd1MpK+6xAaeWPNWOAJGwp43sezhmctawByMwATHksVSnlZkpRo4ejsglSeg+rCAE087htrky9jNsEFgsPcVeYOrqARU5cK
:: U6qz1F05onIFmMtwSujBw/rp1mEFRWupe+aqCikXShtgSZVLgIEnslLplMDzj+n8/BV18W8YC3QmIyIcCb5tUi/kCVFXFBRAw5UK
:: 90J5jFlwDUhMgPTe+bBH/aDkXhdxLyFX6hmG0ebj6Mb4j2QmbbYaoPQLxgwDMZfw4ayp6tvUmLA5bUDlcIBgnx4cfATg0dEVcg2J
:: XrKs8Sob4nPYRFelCT29eEMgGp8Zl82FsB8Iy/OtsCDyRpYEnSs7O/WqLlse+ok9SkKHZyBLibUdOgXEslVm1rQI+qhDKth6MaCZ
:: psg3bWJB1/wPjjyUzsi1ZIIqzVIY6MUAjkIzwshdH5zPcNXViQ3TZoaJUCrpiatVzfkJKG3/YpWj9AhX6I4H6CWvBZCl48lPqfEH
:: yKUHMg/Tv7vpECC5F1oSPQEy7JOBB4Lz2RZwXqLgIPPGyDIyzs7G/YjfJMul8/MC0oB2o5qn8fn373+eHhBAA3OGEfYwNnftAuoS
:: HSwtoXgKLx2PivYDFXWVioiPL6+uLnpivH+cLhvUHRIpK2Gy1U2dgDk2rgEUKswD2O4C22OC7bFPhyc/yPyyaj16qW0vRkYJ5vau
:: rK2ZUB0tNBTP5MU+tNpEKh3DkCxlNASOTRy30oB68rSpSdvhip6PA0tLERo6kbOuIP3inSaYrylYKui5QFQgB8zkCiYReGtm0CCT
:: KOpR3lxDhB0i+wnRKiO3geBDG+bzrdO8Eo4NEGFb11R0zgSOkoSzAEpiS9dE1Yiyhj42jF0/rr1eoJtn7X0AHPTMVkmIqiRrAY7C
:: Msz43gY5E+2UNyK+Wx1CU+MUWFbkrG+DAg6mk2goZAFCcralYYO+FCVtRIF4lWsgq4skw9v2r3SYcqkWPOyJM4kRGMkOkUTbx9H4
:: FYkWlgK9gF7SoRwqYOwBHdRUZMKGBad6oJZPumfRWpKbbN22ltIiGArkcnzx5qHwfvEhnTRZr8NWNNa6ZgTGtHvZH4A8jb+lt16E
:: ony6TMqV/ail8I5RpCTdM1KO9H1jAc2CQajBBhkaAr1yPw8wVA02JH/I0vWcVx2hL5TXUt+eKf7qz27X1mE8348wKDcChAkMTtr4
:: t5brUetXWHHgtIUZUkxFjEA3dRuDA8DfBKaZcVMslYsV6NB23wAquD/IucBiR/v2GNDy4qAPcFiDkZdXr87FK049IsJb4np9fPnQ
:: JvjyQ0Iqad/HG0UL/fOYFv2lsQpjacXHtJt65AqfR1QBR6nrzd1x6+x6L8QvO6XVa9hUGJBgUP3kRu9kClKp18TzNa2jgP8FxFK4
:: /QCGfC6nsqKx2Vo5e4a8s8JMQY72CLo3XKuExLZj75EDr4viiC3cN+Mbsvo6plA28JG7pb1jnqAuKvweYOMd/dwXIxGpEDz6vChk
:: Eh+I9qcHW9C+chgZHB/VjeM4ehwunYza4Iwq3Kl91Za3m9+KsS7pD5zNdVxBy0j/a/zusZQ+qhiiGzq0krWB/Xa/UJtwTGrrhRDr
:: YYIr7N46s45oV87VNv1ccC36MPEiFodImDSJt4+xAwyvsMCX4mJydvrD2TkO4zHl83oi+yO7e/Q5Ebz7c9KGsKFuaqdvtsjJzQTw
:: u1GSjnIGQWMd/D/UHv326D9QSwMEFAAAAAgAVbCHXUdizQnBBgAA0REAAB4AAABkYXRhL3F1ZXN0aW9ucy9HQ1AtQUFJLTA1Lmpz
:: b26dWF1vHLkRfPevaOhFErKyV46V5C4PwUpybAHSQWf57h4OgcHl9O4wmiHnSI5W40P++1WTM/sxXp8cATZgafjRrKqu7vavL4h+
:: x1+iA1McfE+nb04n+cffWg7ROItfHvxSqkgmUCyZGm9q5TtqWt+4wOQW9M671hbGLslYese1sYZe0c/sIz/S7OpfB/2RrpEDA07M
:: V+JXMzl+ZnXpvOyvXcEVeQ4N1jEudPTA3iyMmldM/BjZW1VRcK3X+Hy0voPuWHldTuidc0ssHX50nthiF6JGrB9m745pZWJJ2kSV
:: gpErPBetZipVVbXa2PyhDxoxnkuM127FKUTBIIV5GEhXTt/TwjPAsrrbbLmQLZcmIGzZE7oQuQY6IfpWj46/lLUfuHYPshQxAFqr
:: Y5vCwOGu3gBykDb9r8dTO+9Zx0/KBgSXkJQF6fMuqa/3kmp0OeB1Ubm2oMD+wWjhGMEUALhWVi25oMLptgaQpMvW3iPOCZXd3JuC
:: ju65Wzlf0F+wG8uj0cf4V0Zf2WIb/oZ9bUKQ55+olfKJEHJtFBEJrnP3+KRYxpTTkRzyii5VVCE6QHU8oi6/7QYI+y6tGPGUv888
:: vo9YyV8uf7h7Lu5/3Yt7J7nU4xf6R2hXz5E3UEDBYBqy11HEW8+5kNQKAnCjPD6d37w+ezXAXquoS3wH6C3wNdgDRSM510f0Nyx2
:: UwG02hieRPvto9JR9IAMAfvQfZgQe4/Dri5DZlhp72xXBxJGUzwsv9StV5GrjuYd9dEGWpUGahuUQjWr9GbgoVUTEXUhy3Pk4xR8
:: v4NY4aBP6yJJ9hncrCxwtQU/juj9eQcGraxswotgIIHe2mVlQkmQVByRLzCTaqPDk4xGXnYUvUIODxa3YrMs47Nz8s3XjLZW93ja
:: 4UwYAkaQ9yEVZrFgLxmYDCFEAK9AfwB6FZ/AXhpZ+CSfH8ueegEC0EEVdVuBJ0IY3gi78GLxdWEVAOFrNA04K9b5NREja/BI7I/Y
:: 8wDSki+EJLLQLhZGGzHErI9hFS4GfDSXS4WukB11xPLWs8lil6dWKoEa5CxxzFUYJ/HVJppAsq3bmBYuFXdBijUiErhqXgC92RHp
:: OKZIto1T1jXiuQyffdV1NyY2OOxgvSUQk8u3gl/m3ZMt813bwg7CUhnBC8plliuS1SytJKPgJ4BC7sYyzW6v/g+f3Wzca6x3ANWy
:: 32uqd+IFbcX7jfWH2cfnQvu3vdAy1NWaKrUiEnUq9R2aBXIru1aOCGCn7B3duhCXnu9+vIbLNsteafgzqyrXXZ4DheMJvCsZd81R
:: yVG0MFXMPcERv1y+nABvGHQU1ibif/CXT0u0Rg34Qvai7j/wJ+zkY9LeJE95kgXokS3yRW9J4qSCfCuxJumaPuc+QWTQeHyAqw96
:: kNBQXeXKQl7T2mHPVkkfu+yVSE57VpJ1a50hK7A4DB3T6XQ6mU6nX+bgOnkES9ilDWpvv5PStamUvOv9x4+3z66wf98jhPdulcvD
:: hbNi7HShUo0UI9jIunfxkqumr4ZwCZXiYkEMCSSe2JEw/QjEXk+nJw1WUuMqoztJ3fbbKNS4n3P7HN0920QA2MK5GzGinwxouia5
:: HZVwxZfhoolbYxv0SWk3jCwg2N6gQzsPqf+Myc/20IlelWN//U7opBYQMJ3md35JpnYWPomrbi//HRABiFdtYZwon8OfOOdCGlhR
:: pfiQWPwzyf3H10pkqZoGciSzyOm9258Cx8+c5hXnKBpYfp+gZ9OMYEjOkBpPPLBSzbFII1tkksLTpNaN8yjCEfj79fije70JYYmd
:: kyAtl4Wve65yMSlNkzulCiyKZyy9SpszHH3jtD1MnA+Fu5+OWsSPBHykUMlQQkUrsqIFyw/5fV+0QIPoPf8X0Gct5Jo9onHolkxt
:: KgWXgvqqleqSp4i86PTl9Ll0fveVbjiAiqrYoB8Gzxtb3uziGtjFrXoXYUuEPrOUp6N2otTdD1Pa9fUNHUqzl0a8B1ZpssROHdcd
:: y+GTTH9AC5uM1ErTWDdxZ4wDOs4mrT20FapgmlOlAR+WCtxY+M+tatE3QEOIgaXXyP3TslXwzCi/SSXGBJdlM55Gr2/C0MrCqgtB
:: huRpGBRG3N/uCVoMBGpKQQCznUHhi8F0gHrzALzWWdijdHv4z4Dls+fSs+k3dEib/12AiWLclmAwHAOiEj6/YgzMiiAb9qnODbOy
:: RKlkjJZOCLOR5GueLgT4rc415+yTOshhcGFlbHhFFymWTWxoqUYcnV+//YmCFpShHdBapMZ9H0dXFze31Oz0wgl8TJ6wCXffNt8G
:: 8Iv/vPgDUEsDBBQAAAAIAFWwh12we+BJLQcAAAUSAAAeAAAAZGF0YS9xdWVzdGlvbnMvR0NQLUFBSS0wNi5qc29unVjbbiNFEH3f
:: ryjlZRPJjtmFLLcH5HgXCCSswV6QQAi1Z2o8TXq6h+4eOwNC4h/4Q76EUz1jJzvxKqs8JHLGNd3Vdc6pOp1fnhD9hR+iI50ffUbP
:: zp6Nuj//aDhE7SweHv1Uqki1dyvDFeWOA8WS6crlbGjmbOSbSHPvosucoeOr2fyEgjMbpsJ5ml6QWrON4YujfmlXy8IBK3db49FU
:: trmIFKKyufK5/hOblG57+zZlzlrOIkVH2I+9VQafnQkj8hxc4zPGR7xOuYqK+id0bPQ105vF+Xi2Sye9dULahsgqJ1dQ1oToKnKW
:: x64oaG0axn459xkjwfM+Qc+1UbLucjafXMzxCr1CMbzlSPjZOn8dbt+a9W9Fr7AbAhqPrHdxtNWxdE2kr+Zv7rz0sn8pc1WNkwVs
:: ttE5OxTHs6oCEkcNvj59/uKjo/TO331dM+c9KvSbsmHLXlaZSkD6+m2Qn78LZOU5YRtLz1IC/Fl7XemoN0iDb2oXOKdVizoTcKbA
:: fsP+QWSXUnE65hvOmqhAIyoam6XYkxH9wHuwcMB87KxpE4iTrCPXSYcrKFbVMUU1Ia1SpycUuQIqkcPJALClRIEVP2re9uRYer1e
:: sx+CNHc5AhY4jt7z6MKuu/oPsDlvsmuOCHq9+h317qOns8vwWDw+fBceupOaYKA8iqKLgj3bjGkFEjF3KMj2Xzm3Nvw00FTk8jz9
:: puPp8+mJVClJ80GYZK1eZkEQTsoTwSXFTASSzwlLEttUWDAx55rxC2G3Sj1WmXchUOFVxYnpkw2CnIfosFiuQ+bAGmKVleREPekE
:: yNColfMAUmQVVbgrpfNdgihJIoiI+Sck4LahS+ruF5VbacMDjCVor9/F95eJYyt1H+BlyW2SgpaT6Qya3dWwE+0eCIgeZ3w07h8d
:: wP3CJsjfDeMoNcbUhhVlRktEh9S+sgrnrBzqmJ6DFJmqFSoCHSdyN9ghHUw27egbrrUxD/foc9SXY1Zqu05pDvbp8p2hg9NxbGsp
:: HRCZnG7ZmPG1dVs7SaGnvwdnh2rF2rXzcRwyZa1sgB5Lz/77598XZ2cfng3ARLA0i0EeXT9CIlDMRoh0ze09+bYIs+lNcJwrpU3i
:: OFZReaXtY8E8OyhiSNQ33XH2qNx2TiH6zLgmpx8a2zG3MVHXhndiQmZN4BFtSw21YJDYIEUStiMvV1Uiv/xB3BZpdqSm+fVyOadj
:: bLVYvKJEF3myOOmYfTG9ogm9noIiA54M0Lp0oosQc+2o1rWwsZP9rTbqsg1JPZUSxvCw6b6xaGW+rSNmypIN5uIAqi+RaaGl0aM3
:: oISPhebFYZ1BVp2YROvG2fV4B1VqPvsei3EttXDWVa4Je2S8whx4uPTL0rtmXYq3iVw0hpZYnFw3O7qiG11w1mY4aApCCw3NClMX
:: hQHy6KDIaYRuWzdx7PmPRnv5QgyC4RRTgMScnyQld3mg6sB3UjehpKbOZdXhcNzlhcUNj1ctmPnm5ZxqlcbbIb2tnItSnhW6ds/g
:: A+raep2iQF34sBLFzcWAUQ5N8mMh/PiguiBlOCiTv+1HaKOMliMT2k8aXkB43VQJtkbOK15Kw0yGrEQDEGtyuj4d0bzNlfB98rND
:: MVdciAGKrun63X5cEMQTSn6ffvlqI/zx8Jcows7JItkSmTWZtpKktilfFF4GJqxt2mAlXxRwopj2yXL1ZkdbIQ42wydAgnPwhjvT
:: e2Ba9iBhXJB1OG9Tp+7xzeL1dwOAf+xqJgtX6rr3+JeXVwSHCt4lfQCiezYVQ6czA4Nu8UicPzmA897byInES67cTWqWL/eIoJww
:: AneaJt6HYep6K2b9iKaIaF+ew+TVGC/sR1Lkc73+PgUGVbBpT0kolUyXTvIHGPgMvNZ60w+MbtR6taXGwh4mHnHa40EyzHcA43oD
:: uKELLtAW08udx5KHG1lfnuyRHsFw4bgZ79yZgFQjPrUF0fwukX5MyOEx6SexQ0YIh842oMd0z0ZhBv7gZL1kZ1nMrg9cZNjgMmBT
:: ixJ6WEbyAoTai+PQPcaCgjH0ZwI2s8XisfT49F1DFgvzGgfYjfX9FbHUPh9DWrG92yFSHi2uHSgtImEXQj9yZdTCeQdcVdDH0PU0
:: unUFAUs4Cr3BXeK9Ljzj2mm4HEloQqXO85QlStt0Nx/Rb+pNOYfM626lhCbfwKEGNMt+DsPV1ffaN4oollksgw6VgicbwHWFvSO+
:: 9lyAHiUJugN0vuV25cSsGdXKRfT2fvFYS/vig8OjVqVpm2ZZAaX2Rd7/L+Hp27PtaRrA3TDspH1rnkLNmUavCvH2fpK799BeIwij
:: urKy7CneNLFFVpngW98ZMB3ShMiM8rrou5n0ClWjA6NT7+ZCP353DlQyHv6/AO4s1ziD3GdZRnWKTFupLHONjQPMcBWOoGoKKx2O
:: COB7UocWM6S6N21rFYatlzDUsuv3RPDJr0/+B1BLAwQUAAAACABVsIddUFAU9RkHAACLEgAAHgAAAGRhdGEvcXVlc3Rpb25zL0dD
:: UC1BQUktMDcuanNvbqVY224bNxB9z1cMDBS2AStO0lya5KGQrbRRYyeulaYPRVFQuyMtq11yS3ItK0X/vWfI1UraKnDgPviyF5Iz
:: c86cmdnfHhD9jR+iA50fvKLHzx+fpMu/GvZBW4ObB78WKpD2FAqmXM9m7NhkTFMOS2ZDvrAuDAK7ijx7j0XkgwpMyuRUWjNPz9Sc
:: TaCKK+tW3x+0x9haDvE4JZmBW0M5crK1Z9wrOJUtkglZ45xslVlzw84r2eE0KL+g0DjjX2+dmU6jGq9pHzw1nh3VjlsX/AnNVBbw
:: R0ytlQ9UsnJGm7knlTnrPVyqlRMLWt98azosPdtrKQLlg3WcEwIRVM17DMI71pT4a+h6eLnZ8Vx2/FjwipTDTjnc1JkqNy+M5IWL
:: PdvlXHLAmWqGB8QIzIqCtSVheXkQl//TxjyziF8W/lDGL9nJhkN5IT7eJcOTvWTQWUGVMsAzp0/sAt/ScEzDCO8bM9cGEKlaTXWp
:: wyrFwscAOw5OwzQfAbFGlfoz5/3oaO5iH+Fax/1OzmxsuUxhOVNmQUdLHQqatJtgN3ejMz7uoXhe2ian89H7Hhbp/tBhvx4IQxe0
:: kIeueQ5uudV9g/zt3iCvEEND01KbHDxRdc0mBy1bZJ1aJnRtE+om0BE/nD88oWeP6N0ZDa/G9NPkw3sQelValftj8CzYnXyhQgsw
:: KyoaFwBOys47QzwOOLrWYtJMl2Wbj9Yg7oGWsNUuT3BY5lgBNiqRDyZbnWbWh5RjmWrkwWGJOwNtBlg/qHSel3xIKgThO4zLee5U
:: Hg3t4fQjV9poMOlPBNfvuOQjkUCYUMCfJ0kMenDGsCCwxgbI1zpPkYUpkXoQw9spPIHsvP348WpCGQvmSMjA/r5oP/1iSoFD2Hi+
:: ogVznZwZuMaIGLXauevtTORKYioEhwvBLiDG0yafc7g7WSZNVSmnP8vutswlbBKvE6hjE4/ESVPreZtmvuNRpvFEtRnQyqeYLQsR
:: CDE2bhd3gb1VD8Zrrhm38bYQyK984Aon26oOOwq2tC7vQTjSXklazHvFJsNikcCyj+I1Ai2mrg+DAHT7f/sI1/Anvzeez/bgOTY0
:: HL07ocIuo46LjA2WUPN1IZL4bFUhFFUv9jXaF6DjDHEgj+uSB7s+Lnh1N7K/yFJ5NR6hbyUP9YLpUMx4dUhHUVu7nWFSNPCYrKND
:: CA1euYH0mnZ1vo7zwGe25jwa0YPzLMm8nNuvsJJcSRgeBh1K7qGJlUZVkW9gI4BNKxroncugIbFM9gDFGhGYiKgiw0tKKg3+iCp0
:: Ht0X0ud7U1QandbHlI270MBonJ83WRSwVo+TXdeNiTlKVVMGDZIiReoSMuKPT2hZxPINKWxr+dUqFCKBGp7IgTgMT30zg/Dor9Ho
:: a46Ge9RoyLsOXcsWBSQo1GcnOwYV8UmFOaaIh5k1S0fyWgLYFfm2eE5S6aSjTaE9pWFZ2tXoDP8lZyc/X+D/awal+zV2yzO/FuEC
:: 2iPKJx1XjxrjLiRpRWyYIAgL6asutGlue7zYRHtm3VTnfjuW907wF19iw7poEn6xSLfUOxfRkmYGERBeoEziwVFWSHzBiMkn4tva
:: xour0Q9CBbmITNh02VOcRUslLRyhmqE8yu1KWBbpdre8S2VLa260Elu7fqWDcZujk8S0407JU7hLPS/Q5MvvTu5pk9yn41FM153O
:: om0H+hKBZH7+dIBlFjqopFW5PIvhyLUgEZtheBsbColEqgY9TlyBKCjK2ijQYrqSmGOND6hf/f7sTaV0mSLQbussCPd/hOG7L81G
:: tdM3KouCiwYnRgFAOiSilv5iKXRBSDDCRNHa0/BGzY/auVPk78ZZNHmzjWRSjKVoICwp0gAhg4FsforKoxDA8Qgl+8bqvJM0aShR
:: CdGh+9Or83Gq6B4yDHImu+KAIZMW6Ku3W6V2CpJCZ9H6z0s7VWU3eUn30HbzGEQwu+HECv71gL2w8/gcM5iXot+2Gv3BqYfxpVps
:: OV836AsyOO8xw4FDKCb3RfrlHqTfoprnVoLMEEaEde1jO9bAaV2BtTf833nPSsshvXgsH8nPkGbP5GhqRxLn7wT9g6SmMDrYevBu
:: EwAHiG4E33UetYMyvHBpopxxyKTFEHS1kWrJ+UnXuaXjQUYLmNq3PObHGMldvNEap4nT08tH35CdtSRRQYFLKPfVdtk+Xy+JvRvW
:: cDXlPN8V/XXLDfGWutQ2QNJG7ubEPTF98WhfpzbbyLhHjUZwfPddIywhLc10EB9HnYv9o6q6bwGpfOP7R4MqFmRs9zEPFNonDAqb
:: 3ukU+OKI0s7vzmjbtqnSlramaVOw04JMI9xx2rqtqQs1rklhW/e4EQuQwMU2O4qg5xKDdw/FjxaMRtZwyyYZIGRW63+QsKJs0YM4
:: DfAtZ83ucDZq35uuJINpPLyEijO+2HwdWg9+f/AvUEsDBBQAAAAIAFWwh11bh+umbAcAAHQSAAAeAAAAZGF0YS9xdWVzdGlvbnMv
:: R0NQLUFBSS0wOC5qc29upVhtb9s2EP7eX3HIlzaAkzR77bYPgxOvbYC09eq0xTAMBU1REmeJ1PhiRxv23/ccKSeO6i1FBrRBLFPk
:: 3T0vd8yvj4j+wn+iA10cfE+n355O8sc/ovJBW4OHBx9qEUh7Eoa0KbRTMlDnbNvhqfkdn7CORAhCrkhUQhsfeO30Ap+UCT8eDHva
:: jld6bJnPxKMp7/9KNFpqGz3xqy6mDT3VuigUH+l1oSgafOODKkhdB+WMaKgQQdAT1Qrd+Alt1JI6HIhf57Pn+Dk7I2c3/pACx1/r
:: 3zm+UKsc1WNPBjtRsLYhKZrGD2EiqjOOakrRK0et9qHvtKlIYHvvN9YVFDZaqtv153m9b+yGPuij55qkNSYX5nbVjFe9jcbwZvM+
:: 1Kjal8enX6SslSjIlvz59CC98PdQNGkdF/yjMH6jXDqIF6Sv70L3xV7otKzphbVVo+i8sbEgJLVG9CRkAKT4RxLlcMDgTxS3isIV
:: DhWlRvRIP1jy0ingcHn5akCdmVCQU74DTMpTad0nfAAIFxeTtDAaL0rFJQmfxQZbqIamrrVuhEiO/7lukJ914/rnb2evF6OK5+fn
:: CM8i9YcW98s9xX0JuH1tY1NkFqlrJWMSQ6cceOMTjZeKCuV1ZVBdrhSUgTIo1zntBy4yFkwKvLlUtWhKpgKva7vG9krdW7O5s6C+
:: CCrzO+KnCVoKlguzGGSHhvAo9Cdvpvj6ToRPrDnK5x7Z8pCcwOuOVWPIDXSFPlKOnjYab+Mbu1au6WnpLJgrilabHWZJC7mO0Huh
:: 1+pWfvTGVcLoP0Wq1zS9j4qsAW41UAqEWSujlflEajPtxbK5kyjvYtksBm+Yzi/8iAgLJs0Q6lbJbDkpKN9Dg+1A44eS5Ku9CuxJ
:: OOZA4JIb2ImWyK1QR41ag+k3igMQ6rg6noADSF995Hp/ZGdasnHJWskVXM2hPtcnEBeVusGWeNSKazwuI7QmRQfDM0oVQB6piaLQ
:: qTas490UgSxkdC+xFrvv+JQIfl+KpW5yIiIdyrylZc9VVcUPu9nlsMF4pARq1MgVca2F08IEP6SKXXpKLq/KkruLlTK6sSGPYsGp
:: xoZkK2g5yBn8Z4olWMfe8ElAhY3MIIa+ZcOBQrA5VCFC3LWWxJz3ygV1zQ0NMka8flvL3X71UNJ8vYc0v9hIGxSIYesc4japo2bl
:: lCgAvIbhR7SszhvWS3RI20K8qTUu+9TYkn7xsltqvOD62wb67u0lQWjonLW1q2PK3YIr6mBn6PitRSvPmKC097LlLTJwmvGLYWmZ
:: j0YF4LEiVaFqIPj7+TmdDI3o9fQKvyNAu2EygbCFbXl6OEysylvBYm5WDC5ris4i40/6tV/dwkmdbXRQeJs5gio2SqxSVUbMeAcP
:: fnl1Nd9twvx53EW2lpNDv7RVhbI+FPJv9kB+YeiWZi8UOwVmGp5cCksLNNDQ00IFxttvIboXkLPGyhXjH2rUv7YNDE9IZwEFlNgS
:: d4jKOg1GP6m5ffhOKVlP+FtouQXdJrD16wgMmDcdD2p4VAhTKccT29DVD8da/fmSkF0i27Yp8t7F3qbNzgxu0zLKlQrUaBCul6h2
:: MqlxP5+/S+kAq9xmHgjCt/9i1kNHXyjMnclQZqwldNgwTLpPhknjcn5IHj0sYHDiaWdrZoNBnTS2yo6ZppVkx4011RH3ATBcND0M
:: 9H4LvtqxAClTG4d0neKyp65XEgY02DzQhPNNaLF4jZ88k6E7WNa5V1gRUq+zS+7Syb9BKA5xhByOa8VKpa9I89DkdXJKhCGcH7di
:: LNcGuwuf80ww6mQ6I9ywshhEBBuS/0M+z/bJp7w1SL6qsGconssIj9jVVR5aoyHm5vaacqarnxNNeeBYRq8N2xSPTH5Qn3Cy1gx9
:: dFxJCDE17C0mnoe73AOYKrPLk9mrZKpJZcDasI2z+9yPNO4Gw3hFTO8jayC60VA1IR7fIFke1t9rtfHwUFxzhu4GpKMDsnnyLlx/
:: xBlL2PiJDygCK5rWmPWLPDINlL0R6Xhmcxz9TZHymIaa4iyWtsnT5fgixLWn2ds3c7qanl3+RDcnJwZCHkXcdzXaWuzF9NXQpR9K
:: kO/+4xL7WF1LYMxoMVtk/3g7Ar75MF0gZNvR6dPEB77xTDv2vFSs+wFM5dq220TFyNdAHMdtd2fkntxhTRqsk2KjSYkDWoy21ti2
:: z5dXgYuALtmm+ToKeXrac+cagffOJ+e3LGjMV+eLBcmGJ7TxdDS0ld0BiEF+enz6L5fXCNPDap8BPb94IE7Pnu7FCXfNm/pBZT4R
:: p8QVKfKE0wjd8vxlAJlPKkjz0M0IxI1fav4rQA0Wonf2mKXgjxEa8rhdYFPUUPM82mYN4B62+ozR5o+Iv3zgHFgbLrM6ZE6gWZlV
:: NhpYLDrpGh+8jTzsFlbGTHsWI7qn5QsfPR4mV2hIl6BfuR3xN5y6WrPF422dwPZ3jPQsTwqZOjvTDk4XzUb0no/midyaMnUKVqrJ
:: G1dRjXZL4L/ksZuvdzlon8vJW9+V9iwfPVj9iCqnx88+jwOPfnv0D1BLAwQUAAAACABVsIddCeWKNcIGAABaEQAAHgAAAGRhdGEv
:: cXVlc3Rpb25zL0dDUC1BQUktMDkuanNvbp1YTW8bNxC951cMfHGMSpDdJm3SS6E4gaPUjo1IaQ9FUVC7Iy3jXXJDci1viv73viFX
:: H94ocKBDEEXix8x7M28e89cTon/xh+hI50e/0tmLs0H65+eGfdDW4MujP4uWtCe+U2WjgjZLUobGE1JLNoEK5XJ2FAp8ubuEPP4q
:: eRgaZyjwfaCsVN7rhWb321F3ja3lEo9bUhj4aixXjuVoXHnPWROYqqYMeugD1xSc+sRZsE6zp6fB2pI8l/gG5wxIuWVTydYBWQkL
:: IQzIcWbv2LUniDsnY80w58Cu0kYjx4xsE+pGtnhLcxsKWmijSiz2KyQmezaXtgjFB5rzOlXOu1QQ+audyA3jRty8yX677HxnWaaM
:: sfG8ALw5J9UEWwHBTJVlu93zWvZMA2IB2tQYHeKGzQGVzW5pfDPxR3HHfx28mXVIPvyTUon3yoL480Pef9zD+8R0FK9pFYRXhQpS
:: Dcc7mGx/P36U2XNb1Up4QcUwqMOFJmOyC4pcSt4+Yr6hMi5MgWDJLT4qbUCC1Nt9jRA4Hy1tmbOJRwzlCKpVKHrMXLHyTby5Llov
:: CAO2xjNljfPWka95l81I07kqs6ZMFS1hvFEuFMcexTXXoUfPuW1MXFhqg9pERufT6aF8/LS3D3VW0IW1aCs6L22TAz93pwFf7eyd
:: znHr5eXVUPmhGn5q8iUah4PTGUrbNXN8GM6VR5EtncpjZ/RrO62mBdC4YOmPhLt/lNU/2KHIRRQuOGrDm01J0DTF2GMjxT92lXV9
:: zOMv06zgvCnZ9VGOv04MGjizxiDyQyF+tgfit3ZFuQWO1zWbGXRFIGnphw7umVMAu+CyppznTVS5EluA10LpUshPUpXKFazkTVQm
:: KEG85lEgJ5BJVUM1EEMOeXJ63ogu+BoJkcqc9ZBFhToA07FbRN+wTHqQcIdrO1qlm7S5s1liYaUhbHyvskCoZ/Qc9HOAVbfgK5PK
:: 9WkfO2ed75GFqB4IE65cOQ0FIoCwbOmmDYWVc3LukYmdjusSsPkd2epxikXIVc1LLKpwBiRdLTi0EOISPB8sas+/Mcx8YZsyp9Y2
:: STghz+xE8j16aMiLBY6PAGLC1KoVFaIlQFupFihxBarReQbzxZ9QnjSlwwdUnU+Q8hIEesF9q42Pcj+1O6tBtmNUlQ9CcM0qCD6D
:: iExiKofcIkynl8s4ahB/hmG8FO1xOznVqqIYCGqDbj70qH3FmRIRRNTdLHGN6QjtcbleGq+SYfNwyr2bXr/vETuzVADS2ByxpLXZ
:: aYpDaf15L61pLGEoHAuInsMxPd3CSTkAxJcnEsL49e80Wo8UOcMsH3ckMiYiv5ktO78hGp/6PQIAPQIcPtE32Ayn1Iq7vqXrtPXv
:: yW4Anhr7pE983AQ+Avp8W0v9rhxj0mAOIogdocFmh+nn/QoGyPddB+5C68qAnNzQvETxyxE91sY0gwooTIGKfEDOJAulGflQyn75
:: 5jhLMwd/yXBG8quCMWjFdnUEieAIHpi+KPVi3ZhRz0Cv3nUKwAr+CDISx29dOCUmFOKClnbiM2IFylEJczFmjzI/25oKZKtjV4/E
:: VMpXo935meQVzafNMNpPqoTCHm0frj9evBmexWbFeqwq2SyRjTW7li8S9nY2u6Fnp8+SRPd4eq39LU2ubw42GS/2ssJSRJ3L79kJ
:: FKXH8Ws7tinZARVxcEZJdZjbmJJpx1yrZOe0QXt4FBtoaB/F/KPYspIVStlqE4bzdhg/dD4GF9ZKu5WWZclQepFMQC/jOHBVM5oV
:: BZVaDVTpuXTvxjwWTaXMsFRzluLq7CP4q2pUT48wCcbhGFul7GGQHD6fCRxnp6c9yi45JGurKqYVq1vpzqoOHSA64LmySOVrbJdP
:: fx4uTQQZ9dUpJzIAzIfy/PJbgvlgEGI6x9LdVRNkKG8lVLVH9wP/zw2gxGTOWUxkkla1kCJW6zxxSBriIoZRkmos5O/qs2Q/SKgC
:: xwsgMFfZ7Yg9GEyXdT8lD9NiPj8/HdUvn59svQzYreVBqvxtYj9KYgDjcz/M7Uq6N9KPSr3TvBKm9rB+jW6M/hqbc+m0narqUZ6W
:: BnFH9HZ2dRmlEoh94R6x7/G6lM6y8uTJ4YtsiyfHYay+PN3/ZNta8ZEMOnmxxed7spXx+RN5Gm0fS2uioMXCqULlWbMUMyTqFlWz
:: qq3D8/O7DCybZOViKt3jqaubUaTHF3oRxN9KpoBOZAWzEP81kHXBDaLKD7a1JFTtm4HRX4reePowvgLVKsnUF3b2ays6b2UyYm33
:: ihhffe1E0xRHeJ2pxWHv1J2aZk7X3/nWePL3k/8BUEsDBBQAAAAIAFWwh12J3yupngcAAJwSAAAeAAAAZGF0YS9xdWVzdGlvbnMv
:: R0NQLUFBSS0xMC5qc29unVhhbxs3Ev2eXzEIcEiLSpGdpNfmgN5BcRzHaH1xLaf5cDgUFHe0YsUlNyRXqlIccP/h/uH9kntDrixZ
:: VU6FPySwd7nD4bw3bx79j0dEv+Ef0WNTPf4Lnb48HZRfP3Yck/EODx9/mBs9p8hhycFyjHThfW2ZzqzvKtK+abvE+b3RTCaSqVhZ
:: mvlAc48oribl6O3t7fVoMjknVbNLNL6+JCy4OrvuI1Oaq0RRK2xBydMnDp5Wc3YIh82Uq2iO/+St9k53IUiYwDnT+LfHfeK+lbQj
:: 8i4Hw6OxHKIke9O5fiGev9o+f2MQN/nA27dn27ev/z7ZPn8tz1+rpNrgNV1xUuXD/P5ffRbaIz2dflYurjjIF2NZkF/fL/izgwXH
:: qSturV/3xSs1Q1V+4pD4Vxpf0jg/One1cUzLiCra2XBTb+/o7sCji+/PB6gkqgts0pypUQYhq6VyCYHJz+4FO1rKK+XwWdUnZc2M
:: 9VpbHpBxieugEt5NwBP5eHTFjQ9reqXcYkDTztg0NJvkboPSPEpsueEU1oMMcsYdCCckyWHog56jMoiKcDT1ACq0Fnvs4fgmMFPn
:: rGmM7H/BjXEGFVswTnAf1EvQpnMRRbJrqdQH4yq/imRVm3wb96DGapaoDnuW8jnGBsLuy/HVQ2F/fgD2t35FGmCvfUdt4KVUV3tb
:: DWNSAYVGAk6vKbZmgUwkAUW6A/sa1GmmdOZKxmTTi4VDyHaXD8dbxbuZqbsAohj3s3HY3mns+Nfv6DRDxE5Npf+v3wMQMI6qLsjm
:: Oc+u3UNmwgmM+3Un0Hd0sgfJRFqIGl+xpRWbep6gIi5CSGjy4w9mF+3SfybmFERUaMHcDpU1ywc34YvPqp7UqDGfCvtMg55f4gAt
:: B83Yr4L+xBY1xM9OlFFA6VD9SCtlNp2oqOlsMoCR2wLQUQgmKbBq5PsWJTVQU9QudZG6tso8/OLJhBVaIy/x1uj106dPnwzoyZmy
:: Nu8bKmgqVFaef5lhy82AQJvQS6MIgjz6wNOJ1wtOcQ+5D/0ZIprOJTRL55KxhB3o9ITkODgx2izOacozQTCyq4pkrZPktt95TmPz
:: KCtQVvZd1rRTjIkuHEQ4x8J2yXsbH4ru10d6LXDVoVl6yZDBpEHqSNM1vTj577//883Jn8hsYexbbI3zN7QyaS7HiEoHMzO5B1ES
:: AFbyoo8dmJnWRxG/8XmIgmKgtQipNL9VUFFELfQrGHo7DFiba+g3Sb/Byjk0HkAJJaX98d6qUCMFKbl38iA3WGGpjG2LSRLXDpoW
:: TSzqC/IS+h8zJtGZ0vcxzKSAghC0CZrez156nsGM+XuFNzJTELPZ73HO0pEMeBLUikBkNVXYr+qaVtS4D5u64D7T7lvu9n3HDybF
:: nz83d0GKri0b7UxbVAwl4SDICgaZJoEl11hU6MWzl/TFx84nNZIRSHkSfSkffn3yfACKryiCKrYSzgUIvAfrCq6ZUMXckDkuDjcy
:: LDPzkBOqIDVFWlOlF342o6/oF5OQasajxEALrWkmjSSLhDfKeUAk3KjxflSUF7nWMpJnnc0qRkA1Irs9BtyKPheyDW9Dh6N635Z8
:: TqiBE7EQ5P3ObxquDOqCRHQQssokvRvze3if41ixsETqvOC1jIP8CYfgwx38D0X/m4PowyFVHkS+hsobsS8Q+Ns5uq2ew+JKBltC
:: yCSQ8ZRdLgoyXHrbNSwEh0EJBukXXMsMbvBj/APIZi9cDWT+V0anzPpdLzPE6BlGRuHgvFWLoZ96KmgZQzHrhgXXNm5BSDDDL0Mh
:: 5Qhd3wg5KmyQxeqQiypOQUaydDIcHViwB+e4g+uAKuk78/Rugm31Aj/vN+/7rSn7/pwcmAapSBufF9NDMfz2IIZrMbniyPPgKiIN
:: rJo29QJVF1tVLE4W1kjQnR5uYHxhEo1ojLELT5XoBh0SpeFGVIwRFf8riBIqs+m+MgB32jp4i0Ieb2cxmNlQia/ILbk0vIIclxoj
:: KV5ig1plzRfzfDk6e13kuniqlPfKrW1mmFPlvKQhKXUeJjkpxA8FzJzGfeDl0GoDapYLWG4XbTYbm/ohkhc/tkeGbVNgokJXQARV
:: 3X0ETy7OKF+Scn2ffjLt7z12VSQeC9WMwekZbgpA5aHkeHmAHJfbGV5kbxetbZvKJNq94Rbt3piF3gNi0Clj1dTIcJeqgz076tDH
:: hzxzMJxNb66nyeTb9G3ui+Oq8D7uhr6wfgo6nLuq9UayxSy3EncktgD8mSExLxdqWBIvle/a1oeUzWp9APq3KlQaXYniiDOzoueg
:: gFwl6f3NPtibUYzZh5PtX5aKjxevKrwrgWiUmlbw5HLlehikz05ODkD6qnSdVZ0rXhgoiXnKczq3OiQKRVNtK1OPm3wf4tjfh0VX
:: m64RhwTbKjTFZVMvLBp+M6xbWLCjCI3vtWrMHyGbgdwQycJ+pSH0dokSoB+/oqs8bcehkYHbofwBkGUVgtkT9b+7Eo9EIHFtrmq4
:: 8zvVkiXS/W8vb3/IY11aHwxDXbjaQ/edXHLzqbJjlFPLGD2bTBA2JbnVwOnabv8vHxcmW8hiybIZwFT8BUjRu5UTlfKW/69lt76u
:: CyIg3p0h+oMN/eifj/4HUEsDBBQAAAAIAFWwh12yTqfBpQYAAMQRAAAdAAAAZGF0YS9xdWVzdGlvbnMvR0NQLURFLTAxLmpzb26d
:: V+9v2zYQ/d6/4hBgQDvYjZMt3bovg5I4q4ckTiO3WTcMBi3RFjuJVEnKjjtsf/veUfKPKO6S5kOAmCKPd/fevTv+8Yzob/wR7al0
:: 7yc66NQ/PlXSeWU0lvY+mIqElZRKp2Za6RkJOur1aHRMx2r2tpJ2SV5McknOG8vfU6HyJcluYopC2kSSt0I7kbBFR1MrYV57bJmq
:: 3EsrU5ost/eMU+ElCZ1SUsEmbIxV+pJuMpVkzVW1M1QorQr1WTr6FPxIjPPhYCFumw8uEZrkdKoSJXWy/HmvCdGUwR1EWCcASxGH
:: +87BX1XIbqWVp1JYr3gjx2X0F7zM4aa0zZYtn5u7YPp4ZbrSa5OIOwTjaKF8RnH/vH8yom+DyeMB9fVMaUlS854tUydsKkaqJVmx
:: oJP4vSOl6SQ3VUq8Lma1W3VK5kpQ/xbuaZHTKNy3sXW6cktpL2fSwqLG6XbUWyEFX03lt4LeC9b+afKaGGtl4sfI00Jath/xhvB5
:: m2qHO6gWtRmlHG2nCzRJxZI9knMwaMw4OS+K8iUhCHuXW8bOpCdvEBt8TZETCojVpOtQIirH8cnbUmqn5vhS5Xm3oTJY4+5Szknv
:: eX9pw+U15VSDHmdEbHxtLnmQbP0ALrHXysrx+vy4Ph8Yl8nagRaZYrnFzjGCUFY0tFw6DvugRZkTo+fS+o1B3iRQKYyiyFEsKcgi
:: Fy12nCoXNq+RcblBrJU3yFH+ZPi/2wH/TSb1djGJNh2QjqLKvSrxf2LyqoCcPLdyhvMd4GLSCjertEOVC2R90eHKWGTCk7Ep8ukA
:: VJ6GFGzdszI1kZQrLKYP4hblZSYm0iukoDENN4RNUV2OzLSpvVJ4LjzXgu6CVWqXDNaO4Ld1vgMG57lZ1LQXaRqAxnX17v2ZNVXZ
:: nSxX3rfQfqNmGTLbTeCUwjHlVzspF7jeaFy84ITXVfBrPLwkvyzvqcMwRJcaEF0D+CKExGldY/N4JTjeSYXvd1KBC299xVQKX0Hw
:: com6W6Ih1fllHOUt5Bith0sbiRcNVQRE0eNjwJO+o1AVYmbW1VoIaB7+OPhC6AqZnYjkr6p0D6I/guxwJ5jLvMne2fCa4g/xqH8x
:: Hg0u+hTFNDxroT6qVUSLEiz03JgymVaQdhYzBINeVnnZLto7qj6cfERC6T2krhbnFlbrfG3ah5UohXlQhqcV6tHukcCSl6KghWAl
:: hJDkRqR0xEMBQLgSFts9U1WyKJui1Z6QerNBF1gJEFJ2Wc+Bggf0wZ6o1YqrAJQtjXNqEkrf+ZU2FxJwpqvCZmokmTFOPghi7C0C
:: YPCURooQBXdKvm7l5I1V4FR0NWgBufZ7y9OPZkLPJ5/qH/t0PoxO6TQaRS9aeF5Vk/24mmypaTVxiVXBybbyCi+miB3kXrlaqlJC
:: c+XTCu3VF6Y7LXkU4UY54zwf9nqdHga8ps2VrJsyMZgo7sIWphb4322+zhXgUUFpePwIhZkvu0Yn3DxRY5DLdU+t7+JWiQRzn0cE
:: PC7q9BHyew6tTZqmgJ4uXtYQRnm+lav/Ae4ewk0ZswfKs2AYSJ6cCjSbxmJbX+N19YJ5Flp6l+CYygIX2mra7Hp7DkmDrgq+K2jZ
:: 0xD94TFDFJqh2+S7LrLtCW8FSelklZpu0yUACTd56D03OQQo5hjrg0GMVk0X4qShBW3A5AnrQfjGV9H1aDAaDC+DWO7TZgE102+h
:: Nh5Fx+f9cfzu7GzwWwuF8eDyl348Go/iVp7HZwOcuYwu+k9TvR+/UCoZRJ/bxRKtKHCQA+66DF12M85rUdSqjvIZH/YOX/UOeged
:: 1sIhFnyyO/eCG3/zpqkHoTC51sO5SCyEkJWqaGgrUIp5yp3+K1L/tZmO30TXp+PBaTvR18Ob0PPiUXRx9TQWv945AED8M1HybM7a
:: 5JrCKi0eckG0t4SIxxjWAV7dnsIzUQ8tE4kNhUnVVAEYpu/rHoodopFUnid/ng4ezN3A3y+KVGIkgc1Kh8lP2CSDvfbDb+Bbx8Iz
:: UtXv4dA89ayLciruhfn836PeN6EB2nYrgdHCzGUwcFd8otoLPGOR9btw4VDz2HCrqQeiV9Yv2tABh1dAc/B7nwIZngboQe/xIx3G
:: 9rnCcx7AfZaWS4BnX0hu2g0zamnQdbqq0a3ElDz2iWaARbvJXQB0svSwkWRcIhgcpjykJrDCtz880AVZQxIxMO3Xj2SKm0GtBeXJ
:: dR+FUyeHx7zm1f78ZBTFbYT6t6Wx4Qkaza2590hvQRNVmGRseIa952fYo3Tr2Z/P/gNQSwMEFAAAAAgAVbCHXTs/KwDoBgAAIxEA
:: AB0AAABkYXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDIuanNvbqVX72/jNhL9vn/FIMAh2bs4cXK9tlegODi2dqOe13Ft7Y/e4WDQIm2x
:: kUWVpGK7Rf/3e0PJcaJN6jb9EMARydFw3ps3T/99RfQL/oiOtDz6hi4uTuv/fqqU89oUeHbUo6Ext8rS1FdSG5LCZXMjrCRbFY6s
:: KpXwSpJYLq1aCj5GOG+1cmTucE7QRZeSK7rSy+/xfEtezHN1Rh8znWb7pwuEqayi0qrUrMrK47woJOkitWqlCi/yfEsrofFL48U+
:: M049fCu2V96s8Dvlrf86ai5jyrCKu9R3xaNeuFiFEFb/jNwHwgunfHMCG654wzvcy2qRhy0ftFrv1/u8Hm2wXoicEr7QfnHAi1Ml
:: LK4XF1JtjsLKr00+qbG4op+Jwq2V5b1XvCEsP0Lj8gk0fjCV3ddsbextboR0lIk7RVWB4kmdhgIDqK3XK0Wu1LfKnRGO0loUnh5u
:: mus818WS1tpnlIpSpNoDoUx4cigjMKhKkpXlPfPKOl+DIs26IG/oZ2UNrTNVkJZ7TBGe8z1fGalyWmgcmuMKBxG5KTpSrTh+aXV6
:: n1Z4iVVO2bsa6BZO9+WYPNhTH2VG8D04lssNEjmZA2n8r+hvINOmfvq6heybXPiOBfwkuVSB3xfd026320S5/OL8qxbg0aY01vOL
:: JNjExennppI0/X5ICwPQ4l1bvJAOf3+CDjFQyNSeEGqj0iq0YJmL4pS2wLww6Ah0CjkvlqBDZtacZaaXGR2vhfbHhPSOXVYtFrk6
:: Jner1oQIgr67iUd0q7ZALxUVuu3r7l/ILMiatUMcgW4dvR8OKa0cGk/ZmZZMAXBHu5AXow78NweRj7nJAUwoL6WmAk29KhYmly2w
:: 3+gcXUem8py1E7mvc0CazDJUWtGPRhd8xcCkXODynEwu7BIna96bunC5WvgW9n1TQLU8QUOQSF6tWGsMTZNJPHrbwnygXYj2Uyh+
:: KtJMvRDcL54AtyWQ3J1oV+5PkaYqV0xQ4FDNOw6SibvuKUbzOp0AdKgoXwTVBRMcJJVWamXsYY28fzlCR8USbfNc77GEUmJx0QXP
:: CvQhXtUubWiIPtQd0m3btUSARW7W9CZXG0rUCsj5w83Se7qe/3haO2sBFBDtLUsZcK2hc6pw0Cxo6I7LNU9qGWGyLXG10N2gzYqk
:: 5jRoGg2jfhLgcG7HqQqSb/NtUEymdB3oFDKpQZVMS14Zx/GOXU3LoC+rXIaORav9kenFo4mbYWLW5/0QszNUd1DeXp3X2AB21p3H
:: 0I2rOZ4HtcLsC/2MzD6bcTtVa+rBujb9wBQSVNYR5lV6+3B4Bjjf7uplDY6dz/UyVPpMyBXONqUqrfkRdXwhxl8+2zOsuaXwPJ45
:: 03uSap5exIl1dsth1GEi3sFhOBzCZWv9hLvZaYhu1InbiluOh6aSByH6eB1NIhr0kugkhJ9h0NC3dHzZvfyyc3HZ6V4cB50tQJk0
:: B+8UBjNUOgzbmhwtyHplWRNLQNV5WOIIyqlx/ZQWiBJSBxXWVpRlw9YHl2pkQPMv9Bf6TG1wd+fCxMSGHF4q3e5PIJ8Gd1gur4Rk
:: +W/ID4CXqjEToVMfM+e94/c3HeJKleqFTmfI4OL00b+XLeLU53rj8eTm06x/836UzAbxNIlHCMNzNMg4xM2ij0RQQ0Z/9Xu04hnt
:: /eoZrSgUX99QDv/LNggTFKmhhy1PvtwsKR5wXbRUweQ+4XK5XHDJ3lYpm1tJ301vRijvNri2zzywZrdIfluya8Pbg/tSG4FqczK5
:: 6uiiIzqZgHqJ9DZkVpXusIx3EqsYK9Rp95rnhPyhcaWT/iQCfwFjb9K/png0iD61zdI1PggecKwVvDbD6DYYaZp0POeh/4Qp/voJ
:: sK4xNVK0EWvnjgyB+amB/wAEYl9iloZa8xuzgOJW4dOi8U4gnz5sVSdVrWB1qOA1h/G7OKGLtsoqi9eskILERogKnXQ6+DnDz9fM
:: LhCo5HbyBl84V6wvY2tYt5Vsj89MAfPGVXpj2c3V2otxDtVI3WetpCj6NB72YON6o97wh/9E3OT3vvSFEPzzsFd5N2S36cN3Gzsp
:: NozBFj8cvd6KMEYYhlS4UHo0eJoLCNKCRYX5VH9EVEEVELOQ/OmJ5A9C1FD33c0gGtLZ2RndjJP4ZjQ9CRFn3GXf4vHrFmDJhMs1
:: jsfRMB5F4eDHOLmmf0eT3rSFyNX7eDigD9EkiT5RNBqMYZiTNvdrBRxPokHcT2Yh/MlfX79s5l12f8vXoKaPPoFJr3h601tjWLZ6
:: sv54e8wgfMBjDws8jt8DGPy/FBpBHFytrHB+/zFWmyS0l7z/5nO14/ujNqbOJZjHNxWPoT/vL3knjEXawqFehOk5n1bz38f8V/97
:: 9X9QSwMEFAAAAAgAVbCHXYyBFRwaBgAANhAAAB0AAABkYXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDMuanNvbp1X2W4bRxB891c09GQj
:: pm35yOk4kEjLl2IrpiIjCAJjuNtcTjQ7s5mDNBHk31M9u6TIFQUaehAo7s7RXdVV3fzzDtG/+CM60OXBj/T48H777Z/EIWpn8ezg
:: yNJRo4oZ0zGrmkL0+NC2okY3bLRlcpaGxqWSRiqqqXEL8lywnnOgN+6ceM42BirZqCWXNFlSaig6OnxGOCdFLCsTyxM3neYDazfR
:: hrFjrgsOD+g1jiwdLV0itiF5JqMi3uM60oG0LUwqcbS2FBFn4TwCiO3Fg6hrpoW2pVv8ctDl5xrJLiC9Nn08OpJcfw9Mr4ybKPMp
:: b8C+OHMpUvS6qtiH7gCsP5b1Q2enupKAPiEgXyt/GfIeUgY4cHmKx5ZDQGqb+SpbkiqKVCckIlheP38o549xVjETaBrvAEXA2s2E
:: cK41y6tNI9k08q6R+4kN1xl65b2eyzVqiijpsIvjIG/7r8OkQ+2zsmHBXg46lgX59VaRPN5RJJ9mGnGu+Z+yioJK4EZ5JRlflU2I
:: wl2IzquKMxJhlkA809S7mhbOXyLGi1+xx5FK0YVCGdkIpqcqSAKyqVtX6nBJExejAc7FpeSKQ+dOox720j1eB/XSVii8HrvrdM68
:: QH7BPmrEQkcbQW3jn0k7dbJoPB5RA0Y1IrYxxxl6RJ155hqhTZB73WZmXclhHy9Hu3l5soOXE+dpouImN3+7SVejM1bzJb3yLjXH
:: y3e8zLi+daIij9umztfhPi0ytYG9iDFL1KkyrElzSFJlePv87YV/HdK4PasvruwpZ2nycJwmPYw7v3k/7kF6BIqmCtr/yBWQ98tb
:: Yvl0B5Z/uOQpigdOkjaAwHMKSshbJ7KyxAAfUhFs2gFMjI2AFMgyPApaNipZQJo5KPV0yl4qRNsmxYcwG3yQyKbmKLvmWtHw9A2B
:: yTbroasbBz4eUKs6mPOlqqQYay5myuoAl4ZrmTI7Zgq8l4mhUfCWgs5Rjybrdbuut+VwYvjLxtK7I1cI5boWQaN6rpFA3wC3djmF
:: hgtZ9Go4vtcj9bXyZeHEyM+WsF1LofC6iSE3GCQNy7om1NFVNXxMNpsL8iicjQrrfLilxz3bwf+brUa4EsZaKnLpHBYBC6KzoTMG
:: F2Hn83cXz9/dp4sXL5A1yK9EbkhxrgzOFougS5Fe4V2QrV/Zqc6UH7keQVdK7gF7AuThQn37UeApJ3c7jL7d2QeWvdoT5iag4gEy
:: FY/RFkanSmmIG84zdW2/lOlAwQxtgoWGVOdyugJ9fyFvX4aP7GKip6hxZON5oKrKc5U9SyqrNaxAE8ZS7nwNaroRXIwiIM66iACb
:: xnnoPNXsUXZx2XC/hfciCpe6CR3JItkCdW0g9GtdfOM+0WIOU0adzs5r6OSW3vbdDt42JqzCsJILcX+UvmQEQTDzdvzhvQx2zsP6
:: UMgK85kqBwheGlfMRojwjnX1W2JofjU6TZXOnVImM/ic9jv8ci+vpxzzASN3IjOex15lCTaqUjWLIn2Zil5+KTgf0ONOxrrzBJzP
:: FeYPjAbU2iy8S6L8kL/gXbgniXGtxY0hUF3enPCGxK/1/4rYe+fzrhBLQUFaaymDmWSxSrtH+UfwgTptE91o13kKqlUePszylmr9
:: /sap7aoY4dWw6GrZmlQQ+XrUg8ZclSel1SifjWySfMD/qxGvlW4kVE+IdPhoPetC6NqiG2ACjcu9RJ/oL1y2w3e4255yr8fmGLwg
:: 2hsXtZOzDMu44G6lmlFqJxT6ma4tbrW2MfLvg3e4G94fdsLLqNGmbEd8RT5Z28HcjZ1bLK8EY1zI464dwIekuvPEvOo3U4MarhMw
:: FrE26Nt7MR0MchD9+Wow8IyeXPBnlFUPvsEAqscb35ZkD6/BoPRor5/zkHArE3ryaCdeqB8dcv2v5iKMnBOOCwaS3a1ZSoNBofDO
:: ABSWru+apsV4N7ZfAVF7tpwkg52SCsPAtmjHsnznVGO0mknPXv8WgwhymOXDVkRQgfwo/ekqvpkyIpgaDqrVts13JKwSURoLHz8l
:: 1MBGN+oy69Fz7DA6Tnim5vDcUly1tYadNMkvb47c4Spw21YOa6vO5v11RN75687/UEsDBBQAAAAIAFWwh11IkFBaIwYAALYRAAAd
:: AAAAZGF0YS9xdWVzdGlvbnMvR0NQLURFLTA0Lmpzb26tV9tuGzcQfc9XEH5yAOfqXNq+FL4EiIsmca24RVEUAndJaVlxlxtepAhF
:: /71nyL17E6VGHxKvtNSQc86ZM8M/HjD2N/4xdqTE0Q/s9NlJ+vQpSOeVqfDd0VXFLrQJgl2H7MkiZCfMF1ZKpioha4n/Ks9KlVvj
:: pN2qXDp2nCmtVbU+Ybzieu9V7vAYhPIPWRmcZ5LnBbMyl2orGWe5KWstvcRDvWdmxeRWWjxYIS09Y4M6ZFq5QgrmDTOVxJ9a5Y/Z
:: W7NjrjBBC7Y3AQGqlVoHK9vD/njUZGRqyschoZQwvjqj7C6s5NiZQrqCW2zgQuZyq+J6CuhCiW+zPeNaN6m3mTbBEet8EKtdU3NL
:: H4fxHOPeI/mUhy/wlpdNMn2wizvB4gL8uBJMhFqrnF6V0jm+Bt4lrwIOt+8jXFKENxXPdLcswQlWkCswd3jS48MdxV//0wCWGwuG
:: /JJXbictxTunBfH1SDPPZzTzO7jYcRJG0F6BXKjFeV6ROsBvl/jO2A04bvAkTCIJcYE2XNDi2hr8jM7bZ7yypuyTyHi+0WbNnEnK
:: ajNWrv1xItBUeh+ZTtsm9QgzUY4vlPtW2fB5mlmNpJrc2sQnWjmLOoiamix0I2mMCBor5Nbd0VrSyUQHl8pFIQClyuy0FGtZoqbc
:: Pfk+neH7DDDucH6gUjZucRMqBneojYIMcl5VxrMCAo6iE3AN5i1frVTOXK02PadN4bYF/luhAJOQWkVPKI2AMqR3CaEETgb0wJ+3
:: RjOFV3UAqhEPKpiVNruDfF4HV4wp3CkPX/EpjlYlAk8ovKZtRr85NpYtIggQZnxNUeIJugM66T3euocTNs/V+pdAKc4znpiUXDxC
:: 9h4JR3yipO/J44sZHt+1BUan5aqioqOAoYYF8z2VpINx1yR+gWJacaWHBUp4ryVAkw1jKDxV9Z0j0ybf0MJCcu2LfauBlucVAlMN
:: Kmc0tgCVBo/VoxoNpa9+viIA3veqgKnKsvaHy7bJD+fzqACiTAQQPEL6fB7p45J/XrY7LtsdpywupNzE+lU4redlPWFwUfEa/crf
:: k7OXX/DaSgLo2CldklznHzn6rSmlXarYcjLJembwmQ9rCPWrcg9aQRkFSA0YT3uGY8m+CRNd3KdeTuYJTVNXad5HFZhqWKGRjoPs
:: LChM06WWG0lePSAdQWXqaOnPsnm1HDa26Z4TWskyLSLBaW5vry4RNXZkpB/8sJ1fpMEnRym7aJxgngvMNHLpJGpDRJN+9fTplF6A
:: DxnjXTLBhTeW9AbzUyvq2jHvA9yfzXP/aoZ7amDw1khCbcejkm0s1cGFY/PkemUszTI/LT68b9XiicgMeW6GFt6ZUa1qSWkfLq22
:: oXUGvsCYU3J2fLa1GNksu7bGmxwOeB5WK5zuYdvnJtNPJOpXrpWIbTVGcal3o0Uq+H93uq2Suylrbbe7OntHbbhUcCYavJD7AJoJ
:: bx3V5R2DwCFPnzHB9/fl7fUXapbnuaLhmSY3FGWtzR7ccJaF9Xo/LMtI0aB5i74o2ibl+JYoBpolM9tUtExzlOdzhgXWpVmnlQoc
:: XHOYb2HcYIxUK0obrr/EZlIs+12Af6o5cVAGVGGdAhoz5L0dtudhfG0mlN/IvB15G000+s3h0HkxofkG9Zje03IxtesJv3SqTjV0
:: GGo8W6lnLeN+NH83Q3Nqai0co1HB72vMoVZRk+uAFor2ghwiaP2Bo6BbrsnrY69ll9zzOFv8ZTLy7Ez6nZSHfXbsTV+xywMzyUU3
:: Oe1kVhiz+drsEsehjJj8Py4d38+ijTpRaTJEs1ZlKGfquW343cQfwY13otHoSZb1n7rX8xdJ2hMMXyfvGIPWOsoYotNXL7/JaC5m
:: MXnxdP7y3ud1d8jNebyoY01t1ZaKrx/em0vZCbIa3bF5AMDAMt5BrYy7OazOMbjp/UGY3pRZtDnYAWKws+srRq2+GTlub35mn5Lk
:: PPX06Q27u6V9uLq8AFEb3CMGB6KcQppE4QkinlF010s4rgnokHFCwiwu3RMbqseq2iKOnVD0jm+SFd1BhC5tgCRUQyREai55O9HO
:: GNDbjx+v2Tl3lDV+mYwaRozU6dW3VcKDPx/8C1BLAwQUAAAACABVsIddVFK4XlcGAAA8EQAAHQAAAGRhdGEvcXVlc3Rpb25zL0dD
:: UC1ERS0wNS5qc29unVdtb9s2EP7eX3HIlyZYHLdps27dh8FO0iZb3aZxmqIYhoCWKImzRKokFUcb9t/3HCW/yS7S+UOM2CKpu+fl
:: 7vjHE6J/8Ee0p+K91/Ty+WHz7WslnVdG47e9L6ayFAsvyEtRkK20I5cZ63u5upcxibiXmYiu6nEp7JT+MhNHVopY6ZQSawoSOqaZ
:: VZ5/8IZOc1PFNPbGilQeNk+F9o7+ltaQinNJUV45Ly0VQmNNIbU/os+Z8KQc+UzSBNHRW2NSrG2OMyWH++teG3/z1SH8Jj38NOBc
:: zpBGaRHtWNp7aXPpHO03cU+Ej7KD9gCsH/L6d0anPWSsOfbF5nl4M+UzOn5GmUqz3unVJ9Imlo6OX/ZfLc855XPG2M+xmqKsvKRz
:: nSot6XbUHJGbSOR0cfZmvNx2xtua3N5UOgrpNKtPnh/TaEjXg9FeWPxvm3NkrJWRvxPazaTl7QNeEB6vkXy8heTPWc3gOrDCqZbS
:: OoUctW+YV3qdNtpP3et+/4BKKxOJ94IB4BlyIKM3oHKPMhN2IoJEBGiNzms+yAXgegzs4qwOR2cyMlWZc9hRi2+QnWtDzSW0VZuK
:: Yol/5ZrCGkhN5cEBv6rJliXpQIlcHKh0LEuJD+3zusPtOjCxgQK08eSqsoRJ6EpYAO3JWPpwfdoheImT0LyJfdNEH9TwCL/D7fy+
:: 2G5idi6JVWo3BJ0gSDAaq8iLCdJvnDEzdpobEbuFV9nGWFZFS4Qi4/wSTavcNBAyN7L0IkALmB17WUVZOBfPIqMTlVZWcKwsAWRp
:: ioLRjh+VzSfHUQK5Pl1ZKQss48BvRwgWcsZJOha2bt+FADOFx1MpyyBzq4rVpyw4L3hHzEd0hLZ4F5/OUHEpKhq9skA7ujhTLoC4
:: rg8EpMGisR0lXIMcCQvVPuPIEMnbeUHZ0eYvt9qcgV/wnkjhKytJVN4UwB+ah+0anzDbJMsM5deiOs2ZFEn4ZBkpA9cn8IZAebpX
:: vqZ9eZQeHdKLZ1QoDVW4g0cJHEcZhJSjgJzxa1kC+4V4uAsu7Qez3jUB3Xmfd+vzaRvVAAmwYxm6K5OrqGvSRcojKJErg+zg/7u0
:: E/SfoJnKcjIFU7ob9CffcGAm7qGYKveqRHZLcDfKZXDatma10mM9N0QtgRzc6DIBHi/QkKmxrgOu0GY4CHu8CvDPrdc0VlQ5nKzg
:: YrzmXnHvEs1JcXNUMQfr+xvrFnyHK1WyRJ2TtkPOSBbG1mFX8NU1KpDb2grHH9/hKWrktUTFj8SO/Pz4DX7mtc1Vk0J5gBG46oGS
:: skX+B7pSKT4DPKUqZc6NHKJdM8tGYQ1cOdQcR1V52MxQ8BrxyY67q7GxtM0whCkLAojNTK/7cs7d3LSYwao8Dp2tcv+Doc8odklu
:: ZnSDcpkLuLRL1fqUcqm5JkIkW9avNMBhpRCNtypN13p0YG+o0o8Vihst7c7f1c7F7dXW4iY1Ck/KnSSU0B56WaGcbG3TvxCxMWXr
:: HrNg6RBdAfREouKlTz9U/kPSSPLcWmOfMr3yAWUBAgVZyYqfiF3njaFc2PRxDm6wMpGzVksuq5IEVl05DuJ3UzkDPFNZu1+gjAgj
:: AfqO4x1H7mt+1O466uwSuV/d2qGUXwzP1+QKll2CJug2hroOrecahWRt7v1W7fwURqf5oAORe7YoWsPp+HZHfn96vHmtVMVFH8uh
:: a9cMcS5SmHEUTyU8raC9Kg0rhl4lF7cVDF1yYsx0ObqEUujwypX5xe10sbhced8YPwSu9n+ryppLQp9upfXygQaXwZITqTfvHy0/
:: mQRpJ/R2SJkpMGMqG0aIbpMblOXctON2jNlaRW+Em+5qvJ+3EHPJc2W35rGrmK8wuvu6lGEgh+zCpD/BnWfadKdQDL8Mrt/Teywd
:: hc70HYiPtg1eAbSrtamunaHWkRqKEDzgdL4D0fvBDaWocjNR7zZ/nzzbAtEF6m24GpzrjIspbnW5fFATlfOoMWKM9s/fjA7WLk+q
:: YDHKlXZftSNof3XY3ZhyH8Xu0ocR2DWWKNBukfCiHgX7II7OdNy/OAVxzjQzcAtu2caB5YubD1o4ukVShf7GM28Y6NFSwoTfIQuh
:: xM2g7ObD9cqhHdqwGKnCX35tEkIWhpYt5uO7DqXYBnPZuvSt+sI9OoJM4Sbb45taruaF87ts8eTPJ/8BUEsDBBQAAAAIAFWwh11V
:: U4yhkQYAAEYRAAAdAAAAZGF0YS9xdWVzdGlvbnMvR0NQLURFLTA2Lmpzb26dV11v20YQfM+vWPglNmLFTtK4bYqikGXVduMkTqXC
:: LYLAOJEn8SLyjrkPKWyQ/97ZIylZrBIFfrBgUdy7vZnZ2b13D4g+449oT6V7L+j5k8P628cgnVdG49nePyZQcJIGuQkpDUxRGict
:: 7RdCi5lMqV+KJJPUV3aam+UBeUPG4onzVnhJqVB5RUrP6hVJ6JRO1extkLYivKLd1NjCPaabrCKXmZCnlEmxqKjEq8IdjUph51jG
:: CyqtSaRzWIxevxmTDRoLO5VKuq58ZvSbUmJPY8kLN3e/7TWnMSXv7HCY+rB41OeTdYKMRqIulKWx3jUr0tNmEcSccszq/Etj59I6
:: ElaSU/8CCJyDcjXL/FLy5x0UsPsvzaESxAfA4rywC+nIAzqH99KQS3u0WhQgielUJkjE4BVLZ/1zt05lEFPZJCQRWhtPImGIGrZG
:: OBdIWgeecWBDVY0SZWIhSdCT456TicHGmbApeVVIE/xeDPzSAJkYa5HTLUhbSstLnfIL8ecNHT3doqObTCVZKxMyLepKd5XlrZrN
:: IgproYzeXtHH+B9DsxQKwDDeDGcueYudbLdrXWps4v8wk5b4DsOnwmUrTSyVzygJNu9g35GOlSJlVT45PqbzU5wJRVDIwtiqA/2g
:: pn+oZ0rLETTgkY4XOpGrbHYg3t+O+LOvVK6WUKboQgw1cZ2yCH2tezH1eC5oIXWKA4UyNyJlCm5Hfw0Gw9GIpiqXHCQ2tUWTkMyl
:: 5/plfpkQo6X2bS1XtX3spOd8MHoz+YCzDj8p5yUQGUntkMp+aeUUuaX8acUEWRQmlQeoLxoiXZwhOapT+hOG0KinQyrL+bHLpSz3
:: n50cHx9s940Oya+EDiKn0eiCEgsv+GAmHTpX+jy9pJrTe9L3w3b6UAxSFNC7ht5ZU9FzuRp6E+HA7PBqvDbRaDSuPdoqtxANc4GK
:: ws89lLi3Js8RjGX+jrS6Q6BbgnnAXtHMijLDI660aLsfgYLy0IjjyuE9WrbPB9eEZwuVSCyEHCdIfyfVZ1iU8+1aa+TwOkyORmGy
:: 1etwJM8C6LDA63FruCf2z7dgfwGLSs1dzbWG5bY41tOjZ7CANACF2sHxzYE9fAfcLhQRCFpmUkfvYj7wPTd61kMT0/w9ghKd0a6p
:: g+J2t7FxJitsmEsoIvaT1mObXFzObSEaOz7MdAoiK51QCRXwztAVR91tXeO6iBDctNwOVXFLlwUPkJY6hjemAJ8upBdRN/zBMu1w
:: GYOBCxTpYyi7UbTM1lp+DzqJTGzyHANT5SIf3LxwapS7dPck/uRbntkZYwT7GfJltUubc4t1EoHwKUBKF+PxNfWvL9GF89zR/tqP
:: Hq3Z5N8f0SgXyZyWcpIZMz+oO0wpqh701YPxlYBcJcwLs6XNik2pFwouVLC3GuSAeSJt67CtQfWdFVindwN98NJuayGu1H0lLDxn
:: uN6+w2dbfnTNFsPe7cFjwD+2Q+D5yyH1gzelgiTvSdqPW0i77FbkIWVA7E4HcqhcuRIk8HYO1YEGx8Nipmzaw5Tpa4rmsnLcslKa
:: VHHu2gnnBSamBD2J1Vy0/tsq+3FZRZPtgDyKGTUBNJIJtEyvor/zWKOnahYs927XKuAhS45fA8mQEOy6O5QEv1oQw3KY5CrZ2qw7
:: tNxY5ZtU1rvF3FPpEqtq90IhQJXunhPhT1snQuFhSiU6j6vNkamSOtZ3InyShfLXsQ0yHkhvZBbLJs4vtynXpwN6JxgMtM+iQzP6
:: YHl3KbSLtkN4DS4Iy+M+sOd60kRdU6EcywJehXoTqHN01kTeSaPDcbt2CnP2WNnkd+4+LDhV57RJ4yqjuSpd3DdTrF8Fb2EJS7dl
:: qIyVGkr0bnBG3IrbZZrGf89y+/mrk3x7/0shrB68qpdaU9JwfLVyI4jm3JhZ3jaH/UlQOc+bNDjrXx+0bhXh1XE0SWvfE3nlWOV4
:: PT5ZKMeDWKlKiY4l3Xf6GxsTeonb6CSn3xon7swauHZq/T8Hq3/r2+K+g/rJ8Xb/ameiQxSC4LYKFkVa47Eau+gzBa0Q+VJWL+jd
:: QziYtLcqffj+kAF8HfKcHyfwXlM0v9CX2g7isFf7Ck1ygxaEmyLfnpTLdhcJTJvHS+5u6N247rCc19d4yXR5TnyK635dfA1ZpKaU
:: 4jqBWJQpM40sa4/lq3OKwki8TDsEDXViq9LX9+PE5KFgi+Carxl4+WrUNb9VOcWYSCwbeItRh8jhp/qav34XDX/z0vxd/D54/+A/
:: UEsDBBQAAAAIAFWwh12NH5CIUAYAAMIQAAAdAAAAZGF0YS9xdWVzdGlvbnMvR0NQLURFLTA3Lmpzb26dV1tPG0cUfs+vOOIpkXBC
:: mubWl8qYpKBC4mBCelFVjXeP11NmZzYzszhWVak/or+wv6TfmVkbWByZ8gAY71y/2zn76wOiP/FDtKPLne/oxdPd/N/nlkPUzuK7
:: nZGrG6OVLZg8f26154APUWmrbUVeLUi1pY5kXBVIWxoZ15Y0ic6rimnmPL2kJSsfHtOxDFEeC+GXWZIqCg6BS1KzyJ5e71GplmEX
:: wyPVbYg0lT1VqaaGZelaG6MDF86W2GqWN+byMX2a62JORs+4WBYY61uZEKh2WKTArwHP8CzqS/5+p7uja+SGAVfMEOCrodz3R+ZG
:: NptEZUvlN16lWwNT9mXK++kfWJyO1/ufKIsZNduYjxK9skHLfoKZS8MDRUdDX8xxqPUeN4C42mUku8gYvobwh2Na6DjHUA0sp6q4
:: aJtrcw5kzgEbjrze8ebyaeRfHRyF8x5jfsdBF+xl7r4MSI9vaOSbDRrJ+N9kPnR/C6NCEDJ0ycokFEsV1RX5Bn8ozpUlJyLjS/ZL
:: epbPSA9rZ+Mc9/PcOB8B36PdfG3jcM6rXYTptMiKt61EvwOTRts1+D1Se9T0yBi20eWblTqIPsv1xj0K3mpcMFG3r4Iu6PDgYBvy
:: w83IP7sj8jNWscV+CmesVdSFMgCwdpdw7koJU44L5iu0dmkFxy6NnCnzJzxbSzTdFitMlZDmLAiMLQjNPFKjIrRlw1bY18j18P5o
:: NbRR07QtLjgODHSwWryH/SknBMD++IZLDq558RB3uCfM326A+WfX0kLBzvBs43E0fFR2SW1g/+/f/2hbGGQRvN14l/Z3C8s+4NHM
:: u5pKsWGyvifQ4Bdep3+L69mKA5YpQVWPz4xIcs7zVZRm3ldMs8VDIAUH6O0MHDusV9J+XvYUAWFlII2d0cWSHn56f3ryqMfOOg2P
:: hid0rlm8553p22KiK4ulP54ef4WXc6DSxaAyzvI9OXq+gaNDt6DSAYR9XR2rC0RlDTagXAzyS9lx2KhiznRU8JR9ImOsPJ7GnEjJ
:: peWGGiYUYtEPsk7yxKRR/mIrzkdR5HCJ3AvUQt0ai8/gq0HlUT05YfmkcKatbSd31LYW0ljuUo0Kmw5V4Mg4e/aia9gOxCUq4phw
:: AL7waqoN5vQIO5LCZ6E1iX2D3JUYkkmORpPzHm0YvK7thWsSWGn3PB4qbVFF3thK4hKBd9FnFwt0ORggxsIvEySkZN0Q70nyi6/m
:: XcIhuBaapwyg8umG1IHjUO59AKPedTbDOUR4u2LfEpGI+zRtmJcwasY2QBq1QvnBeunw4jfUcbNMCZrxMNDVHSIu66wTV4+YsVGi
:: sFscnKKTOvvpLPVRPXT3T8YQM6QY7onky41ILinMXWtKWiLd2KYua5XCORwGx0mWwxzxzm4MpiApmGzDIsnGo0X7P2hd147hSiGC
:: oOpBrlQ0HB2DRydf1TpRmFvISnJUTASVBx0kw6QLWqaAaiTJNIfbnqjlSF2P0e3QtFOMTi1GbjU3mSNXz3W3MVe+4ruZ4J6UvfpK
:: FbKMO8OUyBCpQai7PqLUUOQaDZLCtZ4+H9TaimHlQqv6jCmIWwoNF0iigviL9FPZNLcSTxos1yJBsEIqVIp+cK7CUKzmWpuLUYRh
:: pBLBb9eEVDGOA3ttdwmdf0tXBaPfftG4K6XvpZQmWqfaSpHtt2J0Ph7RhP2lRhyM0C+iMAURjEaKAuSbLA3tuqW5+cJwT6Jeb/SW
:: BLSUY5gEeMy0RBIdoF8anHIl6QL8TloT9er/zc6S5FI+Mz7B1Q2vxncjtqJ8qKs54FOXeEvoKkWKu4rdAAu3qOq2kFcx76CSWo7U
:: CCBpF/Tfqdee50U6+T/hStI0O68UsmVov2P4BdUJao0L5y+QBDAotkmlVBonzIWwYNoemW89w15ylsF6COX9+jyuutv0JgRl8BfR
:: xr1IfLm3kUT0x+nNDbXEiwte7dHZvhDZxVQKue5KcNcApQUZBfe/G0660nmDVYksWCng1YWe79HJtAm5jAMmiNFe4NWmq2+pAkFB
:: M4VoC3ErzWfdOdHjrDrKh818GVLp6sJIXrTXT8NcN00WVrb2rY4vyy3OJUUwsAooi4aKJl/j8Oxs3ONu3E6fTNqpVF1WtQBWgzZ1
:: Oyjf1BCjPM9NyRqnt60t8vXuxOKD3x78B1BLAwQUAAAACABVsIdd4DPUes4FAADjDwAAHQAAAGRhdGEvcXVlc3Rpb25zL0dDUC1E
:: RS0wOC5qc29urVdrb9tGEPzuX7FwUdQGrDzaponzpZBlp3HhOI6VpCiKQjiRK/Ga4x17d5SiFv3vnT1SL0auE6FAjEC8B3dnZmeX
:: vx0Q/Y0/okOdHz6np49Pml9/1hyidhbPDn91NSnPNK61ybWdkqIZFzozTJENlxz9giqj4sT5krBBjmJbqY3BFYHchOZeRw5UsafA
:: mbM5zXUsKNTj3uNHVAYKOGG4592cPKuccB3bbEHjxfJlI52Tss1KiBR1if9UWT2gX7Be0E/O4QYaGFfnlKuoxiowhcLVJqcFcqgD
:: /3jY5ucqyS4gvSZ9POpLrs3pMz3FccPtbiyeySIev6nZL9aPB+szw+i8mm4cOV+vDVxZucD+MK3908aQOe85iyNlwxxrzyWEg3Z5
:: i5Rvd5ByaWk71hOaFwvSAWk2HJXOuuiszpQxWLAZcE1LK+RIBYoFkwHgslApH4UseSZEfOAFEMe/qHuVipG9vRfAy0iZAtKhoZwK
:: F0PlYhKEw10t0ZRijhCDnyH3T3BOy5Q73IMsCCkgHluX7HVGWaG8yhBOQFrLSEOHFQSi6uhKFVsEcmhVNOhMDhXiVOhwhRO5DvLi
:: AA1WBucS2vuR9t0O0hqhbvO2QjrnoKdAaOZ0HrZwmxca+9hiu/ycKMjfK9QZhQxxEOpOgK040xPAk/NMZ/yNJJGxjesivZe85iQK
:: 7SvPoCXwaKWVDkVZDRhsXK+PnDXdwgiM5CEeZUZCxShpsJRjgGgbe6STu3JU1zofiTO4Oo5W0ezJwPc7GOjT1LixMjRW9oOAaTif
:: ihwQqvaJeJNYx5bhm6sTwZaFFlHYCVjx+i9nI1YbeYOAxInKvAuB4GxgDBlir3hViN5hlT9K7eAQ1oMOjbMdnZ4+OD09/ZqGV/3j
:: pYmtfGuiY/hMtxpWytpPiqhde3O1tFbEzR2CXnHp/CLAuTiJCL8zlRXcZWdlfPsR8eTOUtjt2TCxsVh8o2vP04aPCJEE1H3z6+L2
:: hlS1qlI6qq3U9RN6e3YMv5AmskgtK4rv3LgQp54FjqbxRNCjfL7Jd39weU6WOf9s4HGbxLhx+dFLPS2oP1PaqLE2Oi5W8R/vJOjT
:: VpOYeSFiTLzA4c4BTPOjdPnuDtN2H+r7rNAz3pOoH+7o/gJK6tWppbcNXNtemfRDoplkTE66ewhCBwBGeUgNgAnTE59IfYb92AH3
:: 5NwTFEdqOCs4l2VQKots8tQe4AFf2sW7ur5lGDs9pPfKoI6/pKsL9JV32U7QZZFe1GH/JvF0B+Av0Q9g6ynZZRviDRS3ywC9UAYu
:: OhqcD44F0XKNJiH11+iURlQUHS0zbUqg1FaXuMFhKFuWQAZ93YtuI0cEVHaQfKVsjUssSiCi4VbTUV5jyphpRbBHuxvg6+FuQYsN
:: 1QYVrYwY1374PrvTea6dAJS7rJaGtPYeSHfLlED+TKM1N1bSg2rdZALLhyYXNusKPHm7zCWiutLBAfjhnMdiVPebyqrmv8Qo7mgB
:: /4dtn/7X2Nm+UaZOFcWxZWisai9zrpQ0BMceBT9DFcdmpjq6vH57cXt10X9/QZfXdNO/vbh+e3y/17qecWLycBj4DGxAZjeqikVo
:: J7skZ7xfexlhhU6ZqSB4jER4fV21j3vN8T+ctqGD8cXHyvn0ClECbRbL1hTZQf88zYtyLDWPjdLsDpfyCeDFG7H35+HraxpjDsEw
:: KlPTXvQ8e3SHWeNaGaqpkE40uHknkkYFdcfOzNQQq6e89hLTWEVUBWzXLJBqaCfLZvI06CgiYclvIhOmMsHh/tiw3t4k3r2WAnJw
:: JUor5413KulOEdnV/n6beQchlbXBt8cy1I2hvO3iDGJTn0FwqNSJTrM7hsc02knYy5DB6KC9pp+qNiX8EDL2H9IXZ9jcctaRx3n6
:: dpDPkEYfzTdEhPfSYwyFte/oYojwAOcqcVz98hzDhRMnEc6TQaQA07s7YmlkxTRVfixdPXPGcJIVVQ4QaA6fJ5qD3w/+BVBLAwQU
:: AAAACABVsIddnPIlMNEGAACNEQAAHQAAAGRhdGEvcXVlc3Rpb25zL0dDUC1ERS0wOS5qc29upVjvbxu5Ef2ev2JgoGgM2E7a5n6k
:: /VDYkpP4Isc6S5fgUBQGtTta8cwlNyTXsq7o/9435EqyN3JVuDBirHfJ4cy8mTeP+ccLon/hH9GBLg/+Sj/+6Sj/9bXlELWzeHfw
:: ZaGLBb13rjJMA+PakgL7O10wqTa6WkVdKGNWVOpQuDv24YgKo0LQc814VrakWoXb8Cq6W7b6dw4wYIOO+o6pVFGR0bdMhedSRyqU
:: L0PaNJl8CjTjufNMITqvbUVxwTVpS2e6+rllv/r7Qeexa8TfAIdzQHh1Kt5PNicN5aSxd5ELWUovcyzD0fiwM4I9Z7Infzj1tfPb
:: L4Ptl6lXBW+/DLdfBsNPB+n1vzu3Cuc9zrtRNizZy8JTWZA+P8r8n3dk/p0zxi27sKlBAgrdAAQ3J8MqRHl1pw1XfETLhNLF6SV5
:: hyVh4VpTkkpRz2GFls7fst9CVxSutZEWCqnRc0LmnQWIlhnpj448q5Lm3tV4jxW2aSPN2uKW496ciwfhlUCmKj5xs9+Qgc+al3J8
:: 4RouxX5cqEih4QJlUnSWezhkO25psRGLJQnOVwolpBKChu/Y9BB6fLYqaxRLt7fxTjzpbxtut0kBOo+ACQW9Xh+eiehfdiD6q2sF
:: gqL1Oq4osqqR56+t9uiJeYszC2cjfCHpI2Jb+FXKMd3yKlAbkLrZalP8qUty4U1ywEcAqjBtua4ZNdMmnSR43qH9siFd1whVRTar
:: E8r9jffoUgsbNaMsMrTrMlq5Vg7fC/ygReJr9seXyVJJ59sIPsrBLweX5x8PpYGz2x8vJz3MhzxXrYkd3xzXnaEHqZAy7YF+pgJ/
:: /0YWuRS6YN40BryUduBtv12HOqiZkbXT0eSZAL/ZAfAHdFrpUsIaZFxSmRiO7+faRJ/9AYRgpTYR2tNY0un4IoAOc8QgQulZDlID
:: qS1BvguQ4u/4+/N4gMaN0uKZOi1L/aQiSpXfItYCaYnssU7Kge/lWW2rfC+4csikY49BLlMAuuaThr2uGTZ3k+nIgU3OlFGgMET9
:: YTodk/C9ZLoH5rntkOm8vhiTKksvkQdpTWE0OF30EP0lyJ6JriwS8sv1KNBSxwX9cFwqpPu+0X71TJy/24HzxXYEHdFiCzrcjF6D
:: ZDJWFDqi+3ANXJRZhZghDczEdWPcCg8BeUEFeLcMGWuMPMFNg/YwRlNEia396kZqeS9U1255PBKWo9Psxtghk5jGaMDr89PpOV1f
:: faHTweB8MqHx1ehi8Os3sDnT1vY4ceXD7pOkOowC4ZH+cMTIiAJC4Eah1PmxaFgXmpTKJvYn27Kbwa1IgpGrnkvC3z8paDaNt6Hj
:: OdxvoTWSWHkgUYqUCrpTppUM8kl1ciTMmCZzwkt6zMhAfgMRVGnEiBGtqFnI6LRtPUNb0ExJ68psES71fwxpWjeCDCyoai+qw5VV
:: NRoiCZlLOCnnpyIfZyNTVcG/9HmAX8ZV9Cq3i+H7PsBTtCuBkb4doQMDGmdhpx46l0peK5M5BwP9uaj8sBOV1Xrc9DXKT5OrT2lA
:: gUOBwKerqbBhCWFgQCvwRSivcHWtY8zi4j2qxnPjgsxz1P3e3I5Y3WKrcbY6NgC9zIOy8grno2CDRkrsuq3/JuQ+Rxl/AeOKD3RR
:: 4qsU0TsuOdM8lG+MqljwNwFBFKPBEayP3WFJGYceQuuwQ6YvbJ8j//SdVKyzZb/93ifxbK2LSS1zTltKWQ/HSc8dIS/ZJvNj0+AD
:: V0PyMUZ4pS0/E+gfn2w/lTpbSjSuGtGXj8kC5p3cA2SOPRA8k59H9DU98T3aNmY9JO20Lvxrka256ukL2poP9/eVrO2I8gHhPAZj
:: AurG1eM8jfTtql1qRAblO5Hcj808uCactdqU/w+tvX1SeqA/unvNWvh3k+i/CI3EgNCCG+y34mD3CO7uEp8v9zcWlMJcV0KrY1xW
:: ZCjA2MvjY+tuANtNPuBGN+Gwo7JuVVcNHSwsmiCzp3BtaGf2m9vCVcMW5e55KeL99Un6efWapoNxlvNot37PXDspcbDgXC4hceFd
:: Wy2EuXPcGFn3q50jipPm2pzmW+myZ2H59vXOHkEsbVY0T15gS5FbuN+AmuDrgxn9ciBPbvjwe8bhMN28umt46psbDfosvEOSa+ju
:: dL+MEmCQOyWUy4wtz1HtG4ETlbZ7Yc98iP8XWB8SJJllC9ZJACoZPuJHUkjpvKyLokY6we6/OS2yZ1uRQuZIh1dLGl9c9IdZ4k9S
:: XqY1pAXL1QZrbZnurx2NQGDJcWI6r9U1rAaN03t1kVIdJEdhgUEIOQCaefv2D71aSANccgwjrrNpXZoiaA+5SnP5v1XFi3+++A9Q
:: SwMEFAAAAAgAVbCHXbKO+NJsBgAAYRAAAB0AAABkYXRhL3F1ZXN0aW9ucy9HQ1AtREUtMTAuanNvbp1XbVMbNxD+nl+xwxegxThp
:: mrbJTNoxxhASgw02TZlOxyPfyWeFO+miFxu30//eZ3V+AccUxh8Y7D2dVnpedtd/viD6B39EOyrdeUdvXx1U374G6bwyGrGdz2OV
:: jCloNVIypVR4QSMxtCohJ+1EJZKMplNjslxSMzchpVx6RzMTqBBaZLJ652sQufIzSsYyuXUHVTBXWmLFAWW5cU7YGXlpCzwVGqmU
:: S8xEIigSi8d0pLLLEL/jaZWq543FBr/tzA9uSj62w7mreyHU4EscI1uZy7v5OoSPOFxt0tJpaZT2bvW0uXp6FfQqfryKXzT6OzH8
:: 7zx3YqyViR8I7abS8sIGL4iPH6D8wwaUbwDXVGhP3pAI3hTCq0TkORCxIrml6VhaSWKFQWLyUGgyVmVKCw9q9viSo9xMqfYrOS8Q
:: z8iLIXhBwMrSWM+hiZLTfc7jSonXQknWGF9LRHDIoEU+c8odUsX7SAofkLm0ZqJS6ciPlXs23MQfqF2xvBH7Pm4n13D/vdukE75H
:: 22RuI/YNWxi7JfqvN6DfAF5WioLhWaJYqlKyQHcd9WbOy4LaIqNCeta+0nMFnhutIEJ+UzlsI0WqwFqSq2LIwZE1Bb2BVxKjU8ew
:: v35JSBS8jCALT6mZ44pdU7Dun9bzZ2NvpXWUCK2Np1spSyZyqvwYmyQm3qQbhvVeGNKEpSJpbwghlVY6B0LrQ+N9LjXMyHcRdGxO
:: WE3klL7dX6NqKTpX2Y3iUSk3OquxYckrQP6QxEaeAyuYOsPlprKSUIIAJCfGQInMiByqQRpyuUby4uDelIB6KhylEkVFpltS/uMj
:: htOsfzAi79gbBLvRA+3dKzSNkCpfBROp4Um25gh4rUDonbXOl/5hfBawzWl2YxPyNBZGaGGkMtDwJNFVduSNbsZ/6oEg2rsyEJCF
:: jYXNZLT1vdrAtdVJv8biudCowVDbVOcG+EdlVvs3kdrkXKmh3Y1VsFdCadKifAsNAVR2WTfnuYQtZywSsA15KthBw97bsfbm0Wa0
:: LC+L6rTsOAtBLWoo+LX46qq2wzDBGyVrSUOKB9zWsH31mcmeoEml3KbMir6qhrpoLqBOU6si4EnATQtGxt5i2/T5XQhqgupibbys
:: 2uLG2tibX8bS90hm8zVicL6qup8KO2RXNk2eA1mGalPRbB5fbMnETxuY+ACPoPpE1OFsj43uSxChLxyKIrNBi6lA305rY5MQ+ozF
:: PCCtYmIAVIjlSt5xeVATHihqqSyYj+EMZfJJXHvSL9hIjPO8p7cmd7QXBV3tQkMFeFIkNsAd8oznqM8Pus+1LxHohZLHGsGJML/c
:: kcvN/cEg0nMcq1GsF9xM1+eGY+UiLw+8u0bJNXptW2YimVHvso0bw3fbkfPzRptIjcHBBBbuGN29KhCOC9uSoi9meIC5gg11dnHS
:: uTpv9M86F4Ne80PrvBEvxiVr6iIEACsOam4cRiPcLUJaeYZHDYkWwCS6xayGs6NMLmWAXE/T+O0pDj92jnq0B2r4w+DoZtC96nxs
:: NfvrHWrDq81O+/r8orfGzYaF3cZV/4wDvUG7ddpo3qxRVWYDXBFMwFoT9up2PP3yaDlbMvLNsLWcBAE0PkDKqfSVxSvoUSEKUZsX
:: ZUhX5YorLo+LGi0o41Sg3slC1VCzQ8L7p/Sx17lA58qe5uQC2eHI+EIc2f2slNWckWJoxPBRWYXtPHsg88jLibqTaW2qUqxv9Jpn
:: ZzTK0QpHCrrc2GcWRW1jBTvh17i7bEnB281zgMWvDlHE8dvdGweWtMS7Mbohx4JUcTIezM3DHyGEOaUrLFbPL8hNRLATgo3z4VDw
:: YBArIjy/mLDZ/qwvWbBhRBIblHLj587arT+6nas+HTf6Dep0o473glXvdzP3rl4/PDzcPeBBBTJ6vwupX163+oggvg9GqNdqw078
:: dX3mazQ/XXep3zhqt6jfodPmupWane4NKgeeHV03P7X6a5TNd/6uWnJy1m5tx9qrly8fdc7/DOMCfXM+FEQziPmSxWzpwtAlVkVQ
:: eZ4doZpHkuQYU3h0F7gIRYBeOY4WltxqM0ULyeCgxWj7JD3389R1KAZBY5iFp+DDwXJAjma+v9Lk8L8fxKyrhYNvf0axXDAK1pWG
:: iGD9elKGevAoBH+Lh6NAJG2osijn+nyUj/+RINbzNQYXS0Sp6lZG9AeJCdo/j8gXf734D1BLAQIUABQAAAAIAFWwh13GeTjLIgsA
:: AGkeAAAJAAAAAAAAAAAAAACAAQAAAABjb25maWcucHlQSwECFAAUAAAACABVsIddiwY9RGIMAACYLwAABQAAAAAAAAAAAAAAgAFJ
:: CwAAZGIucHlQSwECFAAUAAAACABVsIdd1nF5VkkdAAAFaAAABwAAAAAAAAAAAAAAgAHOFwAAbWFpbi5weVBLAQIUABQAAAAIAFWw
:: h12fs7J2+wYAAOoSAAAJAAAAAAAAAAAAAACAATw1AABwb2xpY3kucHlQSwECFAAUAAAACABVsIdd5TDlG4oGAADzEAAADAAAAAAA
:: AAAAAAAAgAFePAAAc2FuaXRpemVyLnB5UEsBAhQAFAAAAAgAVbCHXSmqMN9mBgAA4g8AAAsAAAAAAAAAAAAAAIABEkMAAHZlcmlm
:: aWVyLnB5UEsBAhQAFAAAAAgAVbCHXaBjZbyWAAAAswAAABAAAAAAAAAAAAAAAIABoUkAAHJlcXVpcmVtZW50cy50eHRQSwECFAAU
:: AAAACABVsIddgPkJVkUAAABMAAAACgAAAAAAAAAAAAAAgAFlSgAALmdpdGlnbm9yZVBLAQIUABQAAAAIAFWwh11r+voaAAEAAOsB
:: AAAVAAAAAAAAAAAAAACAAdJKAABkYXRhL3BhcnRpY2lwYW50cy5jc3ZQSwECFAAUAAAACABVsIddoZBDqGkZAADSVQAAFQAAAAAA
:: AAAAAAAAgAEFTAAAc3RhdGljL2Rhc2hib2FyZC5odG1sUEsBAhQAFAAAAAgAVbCHXbDxC4ZkDwAAlzkAABEAAAAAAAAAAAAAAIAB
:: oWUAAHRlc3RzL3Rlc3RfYXBpLnB5UEsBAhQAFAAAAAgAVbCHXf9GP9LbBgAAbhMAABoAAAAAAAAAAAAAAIABNHUAAHRlc3RzL3Rl
:: c3Rfc2VydmVyX2xvZ2ljLnB5UEsBAhQAFAAAAAgAVbCHXVouLUbmBgAArhEAAB4AAAAAAAAAAAAAAIABR3wAAGRhdGEvcXVlc3Rp
:: b25zL0dDUC1BQUktMDEuanNvblBLAQIUABQAAAAIAFWwh12AwqKaGQcAADoSAAAeAAAAAAAAAAAAAACAAWmDAABkYXRhL3F1ZXN0
:: aW9ucy9HQ1AtQUFJLTAyLmpzb25QSwECFAAUAAAACABVsIddSnBqCjQGAABzEAAAHgAAAAAAAAAAAAAAgAG+igAAZGF0YS9xdWVz
:: dGlvbnMvR0NQLUFBSS0wMy5qc29uUEsBAhQAFAAAAAgAVbCHXTpPt0eVBwAArBIAAB4AAAAAAAAAAAAAAIABLpEAAGRhdGEvcXVl
:: c3Rpb25zL0dDUC1BQUktMDQuanNvblBLAQIUABQAAAAIAFWwh11HYs0JwQYAANERAAAeAAAAAAAAAAAAAACAAf+YAABkYXRhL3F1
:: ZXN0aW9ucy9HQ1AtQUFJLTA1Lmpzb25QSwECFAAUAAAACABVsIddsHvgSS0HAAAFEgAAHgAAAAAAAAAAAAAAgAH8nwAAZGF0YS9x
:: dWVzdGlvbnMvR0NQLUFBSS0wNi5qc29uUEsBAhQAFAAAAAgAVbCHXVBQFPUZBwAAixIAAB4AAAAAAAAAAAAAAIABZacAAGRhdGEv
:: cXVlc3Rpb25zL0dDUC1BQUktMDcuanNvblBLAQIUABQAAAAIAFWwh11bh+umbAcAAHQSAAAeAAAAAAAAAAAAAACAAbquAABkYXRh
:: L3F1ZXN0aW9ucy9HQ1AtQUFJLTA4Lmpzb25QSwECFAAUAAAACABVsIddCeWKNcIGAABaEQAAHgAAAAAAAAAAAAAAgAFitgAAZGF0
:: YS9xdWVzdGlvbnMvR0NQLUFBSS0wOS5qc29uUEsBAhQAFAAAAAgAVbCHXYnfK6meBwAAnBIAAB4AAAAAAAAAAAAAAIABYL0AAGRh
:: dGEvcXVlc3Rpb25zL0dDUC1BQUktMTAuanNvblBLAQIUABQAAAAIAFWwh12yTqfBpQYAAMQRAAAdAAAAAAAAAAAAAACAATrFAABk
:: YXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDEuanNvblBLAQIUABQAAAAIAFWwh107PysA6AYAACMRAAAdAAAAAAAAAAAAAACAARrMAABk
:: YXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDIuanNvblBLAQIUABQAAAAIAFWwh12MgRUcGgYAADYQAAAdAAAAAAAAAAAAAACAAT3TAABk
:: YXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDMuanNvblBLAQIUABQAAAAIAFWwh11IkFBaIwYAALYRAAAdAAAAAAAAAAAAAACAAZLZAABk
:: YXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDQuanNvblBLAQIUABQAAAAIAFWwh11UUrheVwYAADwRAAAdAAAAAAAAAAAAAACAAfDfAABk
:: YXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDUuanNvblBLAQIUABQAAAAIAFWwh11VU4yhkQYAAEYRAAAdAAAAAAAAAAAAAACAAYLmAABk
:: YXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDYuanNvblBLAQIUABQAAAAIAFWwh12NH5CIUAYAAMIQAAAdAAAAAAAAAAAAAACAAU7tAABk
:: YXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDcuanNvblBLAQIUABQAAAAIAFWwh13gM9R6zgUAAOMPAAAdAAAAAAAAAAAAAACAAdnzAABk
:: YXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDguanNvblBLAQIUABQAAAAIAFWwh12c8iUw0QYAAI0RAAAdAAAAAAAAAAAAAACAAeL5AABk
:: YXRhL3F1ZXN0aW9ucy9HQ1AtREUtMDkuanNvblBLAQIUABQAAAAIAFWwh12yjvjSbAYAAGEQAAAdAAAAAAAAAAAAAACAAe4AAQBk
:: YXRhL3F1ZXN0aW9ucy9HQ1AtREUtMTAuanNvblBLBQYAAAAAIAAgALIIAACVBwEAAAA=
:: __PAYLOAD_ZIP_END__
