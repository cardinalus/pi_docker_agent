#!/usr/bin/env bash
# ==========================================
# Спільні константи інсталяторів Pi Agent.
#
# Джерело істини для шляхів та імен образів, щоб інсталятори і uninstall
# не роз'їжджались (кожен скрипт раніше дублював ці значення у себе).
#
# НЕ source-ити у pid.sh: згенерований pid.sh має бути самодостатнім —
# він лишається чинним, навіть якщо lib/ або SETUP_DIR зникнуть.
#
# Сумісність з bash 3.2 (macOS): без assoc-масивів і mapfile.
# ==========================================

# Homebrew і локальні біни користувача — там може стояти pi/splash/docker
export PATH="/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin:$PATH"

export SETUP_DIR="$HOME/pi-setup"
export PI_HOME="$HOME/.pi-docker"
export BUILD_DIR="$HOME/.pi-docker-build"
export IMAGE_NAME="pi-python-dev"
# Мітка контейнерів сесії Pi Agent (docker ps --filter "label=$SESSION_LABEL").
# У шаблоні pid.sh — власний літерал: той скрипт має бути самодостатнім.
export SESSION_LABEL="pi-agent-session=true"