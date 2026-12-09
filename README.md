# Пульт для Flashforge Adventurer 5M + ESP32-CAM

Приложение (APK) → сервер на Render ⇄ ESP32-CAM (дома) → принтер (порт 8898).
ESP32 сама подключается к серверу наружу, поэтому роутер настраивать не нужно.

## 1. Принтер
1. Включи **LAN-режим** (Настройки → Сеть/Wi-Fi) — без него API (порт 8898) не отвечает.
2. Узнай **серийный номер** (наклейка / экран «О принтере») и **check code** (код проверки в настройках LAN-режима).
3. Закрепи принтеру IP в роутере (DHCP-резервирование).

## 2. Render
1. Залей репозиторий на GitHub.
2. Render → **New → Blueprint** → выбери репозиторий (файл `render.yaml`).
3. В переменных окружения заполни `PRINTER_SN` и `PRINTER_CHECK_CODE`.
   `API_TOKEN` и `DEVICE_TOKEN` сгенерируются сами — скопируй их.
4. Free-план «засыпает» через 15 минут простоя. Чтобы не спал — пингуй `https://ТВОЙ-СЕРВИС.onrender.com/health`
   раз в 5 минут (UptimeRobot) или возьми платный план.

Необязательные переменные: `TIMELAPSE_SEC` (период кадров таймлапса, по умолчанию 60), `STREAM_FPS` (по умолчанию 4).

## 3. ESP32-CAM
Arduino IDE: плата **AI Thinker ESP32-CAM**, PSRAM **Enabled**, Partition **Huge APP**.
Библиотеки: **WebSockets** (Markus Sattler), **ArduinoJson 7**.
Открой `firmware/esp32cam_bridge/config.h`, впиши Wi-Fi, адрес Render, `DEVICE_TOKEN`, IP принтера → прошей.
(Прошивка через USB-программатор, GPIO0 → GND на время заливки.)

## 4. Приложение
Залей в GitHub → вкладка **Actions → Build APK** (запустится сам, либо Run workflow) →
скачай артефакт `printer-apk`, поставь APK на телефон.
При первом запуске введи адрес сервера и `API_TOKEN`.

## Отладка
`GET https://СЕРВЕР/api/debug/detail?token=API_TOKEN` — покажет сырой ответ принтера на `/detail`.
