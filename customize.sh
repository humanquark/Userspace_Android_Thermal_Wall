#!/system/bin/sh
# KernelSU / SukiSU 安装脚本
SYS=${TW_SYS:-/sys}
if [ -n "$MODPATH" ] && [ -f "$MODPATH/thermal_lib.sh" ]; then
  . "$MODPATH/thermal_lib.sh"
fi

# 安装回显语言：TW_LANG（测试覆盖）→ getprop persist.sys.locale →
# getprop ro.product.locale → getprop ro.product.locale.language → $LANG；
# 取主语言码（zh/en/ar/fr/ru/es），未知回退 English。没有 getprop 时安静跳过。
install_detect_lang() {
  local _loc="" _v _p _code
  if [ -n "${TW_LANG:-}" ]; then
    _loc=$TW_LANG
  else
    for _p in persist.sys.locale ro.product.locale ro.product.locale.language; do
      command -v getprop >/dev/null 2>&1 || break
      _v=$(getprop "$_p" 2>/dev/null) || _v=""
      if [ -n "$_v" ]; then
        _loc=$_v
        break
      fi
    done
    [ -n "$_loc" ] || _loc=${LANG:-}
  fi
  _code=$(printf '%s' "$_loc" | tr 'A-Z' 'a-z' 2>/dev/null)
  _code=${_code%%[._@-]*}
  case "$_code" in
    zh|en|ar|fr|ru|es) TW_ILANG=$_code ;;
    *) TW_ILANG=en ;;
  esac
}

# 精简回显文案。TW_TXT_TITLE 标题；TW_TXT_C1..C4 核心说明；
# TW_TXT_W1/W2 注意；TW_TXT_DONE 完成；TW_TXT_DEV 开发者；
# TW_TXT_OLD/KMOD/KMOD_TRY/FREED 旧版清理提示。
install_load_messages() {
  case "$TW_ILANG" in
  zh)
    TW_TXT_TITLE="温控墙 0.7.1-alpha"
    TW_TXT_C1="用户态读 CPU 结温并写各集群 scaling_max_freq；越墙立即限频，回落释放。"
    TW_TXT_C2="常规上限为硬件最高 90%；高性能模式 100%，温度墙继续生效。"
    TW_TXT_C3="WebUI 拖动温度墙后按“应用”才生效；拖动本身不会写入。"
    TW_TXT_C4="WebUI 与安装回显自动跟随系统语言（中文/English/العربية/Français/Русский/Español，未知回退 English）；WebUI 可检查并下载更新。"
    TW_TXT_W1="如装有 thermal_restore_16 请先卸载；建议先停用其它 CPU 调校/超频模块或 App。"
    TW_TXT_W2="安装不会强制启用温控墙；未知设备或预检失败时保留系统默认温控（安全模式，需在 WebUI 手动确认）。"
    TW_TXT_DONE="安装完成，重启后生效。打开管理器 → 模块 → WebUI"
    TW_TXT_DEV="开发者: Deepseek V4.1Flash, humanquark"
    TW_TXT_OLD="发现旧版残留，正在停止旧进程并释放频率..."
    TW_TXT_KMOD="已卸载旧版内核限频模块 thermal_wall.ko"
    TW_TXT_KMOD_TRY="已尝试卸载旧版内核限频模块 thermal_wall.ko"
    TW_TXT_FREED="已释放旧版本留下的 scaling_max 请求"
    ;;
  ar)
    TW_TXT_TITLE="جدار الحرارة 0.7.1-alpha"
    TW_TXT_C1="في وضع المستخدم: يقرأ حرارة تقاطع CPU ويكتب scaling_max_freq لكل عنقود؛ يحدّ التردد عند بلوغ الحد ويطلقه عند التبريد."
    TW_TXT_C2="السقف العادي 90% من الحد الأقصى للعتاد؛ وضع الأداء العالي يرفعه إلى 100% مع بقاء جدار الحرارة فعّالًا."
    TW_TXT_C3="في WebUI، سحب جدار الحرارة لا يغيّر شيئًا حتى تضغط «تطبيق»."
    TW_TXT_C4="تتبع واجهة WebUI ومخرجات التثبيت لغة النظام (中文/English/العربية/Français/Русский/Español؛ غير المعروف يعود إلى English)؛ ويمكن لـ WebUI التحقق من التحديثات وتنزيلها."
    TW_TXT_W1="إن كان thermal_restore_16 مثبتًا فأزله أولًا؛ يُفضّل تعطيل وحدات/تطبيقات ضبط تردد CPU أو رفع تردده."
    TW_TXT_W2="التثبيت لا يفرض تشغيل جدار الحرارة؛ الأجهزة غير المعروفة أو الفحص الفاشل تُبقي ضبط الحرارة الافتراضي للنظام (الوضع الآمن، يؤكَّد من WebUI)."
    TW_TXT_DONE="اكتمل التثبيت — أعد التشغيل ليصبح ساريًا. افتح المدير → الوحدات → WebUI"
    TW_TXT_DEV="المطوّر: Deepseek V4.1Flash, humanquark"
    TW_TXT_OLD="تم العثور على بقايا إصدار قديم: إيقاف العمليات القديمة وتحرير الترددات..."
    TW_TXT_KMOD="تمت إزالة وحدة النواة القديمة المحدِّدة للتردد thermal_wall.ko"
    TW_TXT_KMOD_TRY="تمت محاولة إزالة وحدة النواة القديمة المحدِّدة للتردد thermal_wall.ko"
    TW_TXT_FREED="تم تحرير طلبات scaling_max المتروكة من الإصدار القديم"
    ;;
  fr)
    TW_TXT_TITLE="Mur thermique 0.7.1-alpha"
    TW_TXT_C1="Espace utilisateur : lit la température de jonction du CPU et écrit scaling_max_freq de chaque cluster ; bride au mur et relâche au refroidissement."
    TW_TXT_C2="Plafond normal : 90 % du maximum matériel ; le mode haute performance le porte à 100 %, le mur reste actif."
    TW_TXT_C3="Dans le WebUI, glisser le mur de température ne fait rien tant que vous n'appuyez pas sur « Appliquer »."
    TW_TXT_C4="WebUI et installation suivent la langue du système (中文/English/العربية/Français/Русский/Español ; inconnue → English) ; le WebUI peut vérifier et télécharger les mises à jour."
    TW_TXT_W1="Désinstallez d'abord thermal_restore_16 s'il est présent ; désactivez les autres modules/apps de réglage ou d'overclocking du CPU."
    TW_TXT_W2="L'installation n'active pas le mur de force ; appareil inconnu ou précontrôle échoué : réglages thermiques système conservés (mode sûr, à confirmer dans le WebUI)."
    TW_TXT_DONE="Installation terminée — redémarrez pour appliquer. Ouvrez Gestionnaire → Modules → WebUI"
    TW_TXT_DEV="Développeur : Deepseek V4.1Flash, humanquark"
    TW_TXT_OLD="Ancienne version détectée : arrêt des anciens processus et libération des fréquences..."
    TW_TXT_KMOD="Ancien module noyau limiteur thermal_wall.ko retiré"
    TW_TXT_KMOD_TRY="Tentative de retrait de l'ancien module noyau limiteur thermal_wall.ko"
    TW_TXT_FREED="Demandes scaling_max laissées par l'ancienne version libérées"
    ;;
  ru)
    TW_TXT_TITLE="Тепловая стена 0.7.1-alpha"
    TW_TXT_C1="В пользовательском пространстве: читает температуру перехода CPU и пишет scaling_max_freq каждого кластера; ограничивает у стены и отпускает после остывания."
    TW_TXT_C2="Обычный потолок — 90% аппаратного максимума; режим высокой производительности поднимает его до 100%, стена остаётся активной."
    TW_TXT_C3="В WebUI перетаскивание температурной стены ничего не меняет, пока не нажать «Применить»."
    TW_TXT_C4="WebUI и установка следуют языку системы (中文/English/العربية/Français/Русский/Español; неизвестный → English); в WebUI можно проверить и скачать обновления."
    TW_TXT_W1="Если установлен thermal_restore_16, сначала удалите его; отключите другие модули/приложения настройки или разгона CPU."
    TW_TXT_W2="Установка не включает стену принудительно; на неизвестных устройствах или при провале проверки остаются системные настройки (безопасный режим, подтвердить в WebUI)."
    TW_TXT_DONE="Установка завершена — перезагрузитесь. Откройте Менеджер → Модули → WebUI"
    TW_TXT_DEV="Разработчики: Deepseek V4.1Flash, humanquark"
    TW_TXT_OLD="Найдены остатки старой версии: остановка старых процессов и сброс частот..."
    TW_TXT_KMOD="Старый модуль ядра-ограничитель thermal_wall.ko удалён"
    TW_TXT_KMOD_TRY="Предпринята попытка удалить старый модуль ядра-ограничитель thermal_wall.ko"
    TW_TXT_FREED="Запросы scaling_max, оставшиеся от старой версии, сброшены"
    ;;
  es)
    TW_TXT_TITLE="Muro térmico 0.7.1-alpha"
    TW_TXT_C1="En espacio de usuario: lee la temperatura de unión del CPU y escribe scaling_max_freq de cada clúster; limita en el muro y libera al enfriarse."
    TW_TXT_C2="Límite normal: 90 % del máximo de hardware; el modo alto rendimiento lo sube al 100 % y el muro sigue activo."
    TW_TXT_C3="En el WebUI, arrastrar el muro de temperatura no hace nada hasta que pulsas «Aplicar»."
    TW_TXT_C4="WebUI y la instalación siguen el idioma del sistema (中文/English/العربية/Français/Русский/Español; desconocido → English); el WebUI puede comprobar y descargar actualizaciones."
    TW_TXT_W1="Desinstala primero thermal_restore_16 si lo tienes; desactiva otros módulos o apps de ajuste/overclock del CPU."
    TW_TXT_W2="La instalación no activa el muro a la fuerza; dispositivo desconocido o preflight fallido conservan el control térmico del sistema (modo seguro, confirmar en WebUI)."
    TW_TXT_DONE="Instalación completada: reinicia para aplicar. Abre Gestor → Módulos → WebUI"
    TW_TXT_DEV="Desarrolladores: Deepseek V4.1Flash, humanquark"
    TW_TXT_OLD="Se encontraron restos de la versión anterior: deteniendo procesos antiguos y liberando frecuencias..."
    TW_TXT_KMOD="Módulo de kernel limitador antiguo thermal_wall.ko retirado"
    TW_TXT_KMOD_TRY="Se intentó retirar el módulo de kernel limitador antiguo thermal_wall.ko"
    TW_TXT_FREED="Solicitudes scaling_max heredadas de la versión anterior liberadas"
    ;;
  en|*)
    TW_TXT_TITLE="Thermal Wall 0.7.1-alpha"
    TW_TXT_C1="Userspace: reads CPU junction temperature and writes each cluster's scaling_max_freq; limits at the wall and releases when cool."
    TW_TXT_C2="Normal ceiling is 90% of hardware maximum; high-performance mode raises it to 100% while the wall stays active."
    TW_TXT_C3="In the WebUI, dragging the temperature wall does nothing until you tap Apply."
    TW_TXT_C4="WebUI and installer follow the system language (中文/English/العربية/Français/Русский/Español; unknown falls back to English); WebUI can check and download updates."
    TW_TXT_W1="Uninstall thermal_restore_16 first if present; disable other CPU tuning/overclocking modules or apps."
    TW_TXT_W2="Installation does not force-enable the wall; unknown devices or failed preflight keep system thermal defaults (safe mode, confirm in WebUI)."
    TW_TXT_DONE="Installation complete — reboot to take effect. Open Manager → Modules → WebUI"
    TW_TXT_DEV="Developer: Deepseek V4.1Flash, humanquark"
    TW_TXT_OLD="Old version residue found: stopping old processes and releasing frequencies..."
    TW_TXT_KMOD="Removed the old kernel limiter module thermal_wall.ko"
    TW_TXT_KMOD_TRY="Tried to remove the old kernel limiter module thermal_wall.ko"
    TW_TXT_FREED="Released scaling_max requests left by the old version"
    ;;
  esac
}

# ui_print 由管理器提供；脱离安装器单独执行时退化为普通输出，不报错。
if ! command -v ui_print >/dev/null 2>&1; then
  ui_print() {
    printf '%s\n' "$*"
  }
fi

# 安装时检测/清理旧版本进程。只按独立参数精确匹配本模块脚本名或烤机负载
# 标记，不会误杀命令行里恰好带有这些字符串的 shell/编辑器/测试进程。
install_candidates() {
  ps -A -o PID,ARGS 2>/dev/null | \
    grep -E 'thermal_daemon\.sh|thermal_watchdog\.sh|thermal_test\.sh|thermal_wall_stress' | \
    awk '{print $1}' 2>/dev/null
}

install_ours_running() {
  local _pid _m
  for _pid in $(install_candidates); do
    tw_is_uint "$_pid" || continue
    for _m in thermal_daemon.sh thermal_watchdog.sh thermal_test.sh thermal_wall_stress; do
      tw_proc_mark "$_pid" "$_m" && return 0
    done
  done
  return 1
}

install_kill_ours() {
  local _sig=$1 _pid _m
  for _pid in $(install_candidates); do
    tw_is_uint "$_pid" || continue
    for _m in thermal_daemon.sh thermal_watchdog.sh thermal_test.sh thermal_wall_stress; do
      if tw_proc_mark "$_pid" "$_m"; then
        kill -"$_sig" "$_pid" 2>/dev/null
        break
      fi
    done
  done
}

install_detect_lang
install_load_messages

ui_print ""
ui_print "  $TW_TXT_TITLE"
ui_print ""
ui_print "  - $TW_TXT_C1"
ui_print "  - $TW_TXT_C2"
ui_print "  - $TW_TXT_C3"
ui_print "  - $TW_TXT_C4"
ui_print ""
ui_print "  ! $TW_TXT_W1"
ui_print "  ! $TW_TXT_W2"
ui_print ""
if [ -d "$MODPATH" ]; then
  # 清理旧版本（例如 4.0.0 的 thermal_wall.ko / post-fs-data.sh / web_server.sh）
  # 遗留文件，避免升级后旧内核限频模块继续被加载。
  rm -rf "$MODPATH/kernel" "$MODPATH/post-fs-data.sh" "$MODPATH/web_server.sh" \
         "$MODPATH/webui" 2>/dev/null

  # 自动修复旧版本卸载不干净：旧版在“卸载”时只会被管理器打上 remove 标记，
  # 或者旧守护/烤机进程仍在运行、留下 test_wall=70。只在发现明确证据时修复，
  # 不动其他模块，也不碰系统 trip/cooling。
  MODID=$(sed -n 's/^id=//p' "$MODPATH/module.prop" 2>/dev/null | head -n 1)
  [ -n "$MODID" ] || MODID=thermal_wall_95
  LIVE="/data/adb/modules/$MODID"
  _repair=0
  if [ -e "$LIVE/remove" ] || [ -e "$LIVE/test_wall" ] || [ -e "$LIVE/test_boost" ] || \
     [ -e "$LIVE/kernel" ] || [ -e "$LIVE/post-fs-data.sh" ] || \
     [ -e "$MODPATH/test_wall" ] || [ -e "$MODPATH/test_boost" ]; then
    _repair=1
  fi
  if install_ours_running; then
    _repair=1
  fi
  if [ "$_repair" = 1 ]; then
    ui_print "  - $TW_TXT_OLD"
    [ -d "$LIVE" ] && : > "$LIVE/stop" 2>/dev/null
    install_kill_ours TERM
    sleep 1
    install_kill_ours KILL
    if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
      command -v rmmod >/dev/null 2>&1 && rmmod thermal_wall 2>/dev/null
      [ -d /sys/module/thermal_wall ] && /system/bin/rmmod thermal_wall 2>/dev/null
      ui_print "  - $TW_TXT_KMOD"
    fi
    rm -f "$LIVE/test_wall" "$LIVE/test_boost" "$MODPATH/test_wall" "$MODPATH/test_boost" 2>/dev/null
    rm -rf "$LIVE/kernel" "$LIVE/post-fs-data.sh" "$LIVE/web_server.sh" "$LIVE/webui" 2>/dev/null
    SYS=${TW_SYS:-/sys}
    if [ -f "$MODPATH/thermal_lib.sh" ]; then
      . "$MODPATH/thermal_lib.sh"
      tw_discover_clusters
      tw_validate_clusters
      if tw_all_powersave; then
        tw_repair_governor
      fi
      tw_release_all_max
    fi
    ui_print "  - $TW_TXT_FREED"
  fi
  if grep -q '^thermal_wall ' /proc/modules 2>/dev/null || [ -d /sys/module/thermal_wall ]; then
    command -v rmmod >/dev/null 2>&1 && rmmod thermal_wall 2>/dev/null
    [ -d /sys/module/thermal_wall ] && /system/bin/rmmod thermal_wall 2>/dev/null
    ui_print "  - $TW_TXT_KMOD_TRY"
  fi
  chmod 0755 "$MODPATH/thermal_daemon.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_watchdog.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_ctl.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_test.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_preflight.sh" 2>/dev/null
  chmod 0755 "$MODPATH/thermal_lib.sh" 2>/dev/null
  chmod 0755 "$MODPATH/service.sh" 2>/dev/null
  chmod 0755 "$MODPATH/uninstall.sh" 2>/dev/null
fi
ui_print "  ✓ $TW_TXT_DONE"
ui_print "  · $TW_TXT_DEV"
ui_print ""
