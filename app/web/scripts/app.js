/* app.js — FanControl 交互与渲染 */
(function () {
  'use strict';

  var $ = function (id) { return document.getElementById(id); };
  /* 发布前把下面的仓库地址换成你的 GitHub 仓库 */
  var REPO_URL = 'https://github.com/GeLith/AlienFanSuite';

  var L = function (s) { return window.I18N ? window.I18N.t(s) : s; };
  var LZ = function (el, zh) { return window.I18N ? window.I18N.setText(el, zh) : (el.textContent = zh); };
  var IH = function (el, html) { return window.I18N ? window.I18N.setHTML(el, html) : (el.innerHTML = html); };

  /* ---------- 高频更新基础设施 ----------
     telemetry 每秒推送，renderState 会被反复调用。缓存 DOM 引用 + 脏值写入，
     避免重复的 querySelector / innerHTML 重建 / 全树 i18n apply。 */
  var E = {};                       /* 常用元素引用缓存，init 时一次性采集 */
  var lastText = Object.create(null); /* 文本内容脏值表 */
  var lastAttr = Object.create(null); /* SVG 属性脏值表 */
  var lastClass = Object.create(null);/* class 状态脏值表 */
  var pendingCurveDraw = false;      /* drawCurve 的 rAF 合帧标记 */

  function setText(el, key, text) {
    if (!el) return;
    if (lastText[key] === text) return;
    lastText[key] = text;
    if (el.textContent !== text) el.textContent = text;
  }
  function setAttr(el, key, name, val) {
    if (!el) return;
    var k = key + '|' + name;
    if (lastAttr[k] === val) return;
    lastAttr[k] = val;
    el.setAttribute(name, val);
  }
  function setClass(el, key, cls, on) {
    if (!el) return;
    var k = key + '|' + cls;
    if (lastClass[k] === on) return;
    lastClass[k] = on;
    el.classList.toggle(cls, on);
  }
  /* 语言切换后清脏值表，强制下一拍 renderState 重写所有动态文案 */
  function invalidateTextCache() {
    lastText = Object.create(null);
    if (AF.lastState) renderState(AF.lastState);
  }

  var TEMP_MIN = 30, TEMP_MAX = 100;
  var curvePoints = [];      /* [{t, b}] 工作副本 */
  var activeName = '';
  var dragging = -1;
  var lastGMode = -1;
  var lastPower = -999;
  var driverStatus = null;
  var afxDragKbUntil = 0;
  var afxDragChUntil = 0;
  var afxDraggingKb = false;
  var afxDraggingCh = false;
  var fanFixDragging = [false, false];
  var fanFixHoldUntil = [0, 0];

  var AFX_PROFILE_ZH = {
    'Daily': '日常',
    'Focus': '专注',
    'Night': '夜间',
    'Movie': '观影',
    'Lights Off': '熄灯',
    'Custom': '自定义'
  };
  function afxProfileLabel(id) {
    return L(AFX_PROFILE_ZH[id] || id || '自定义');
  }

  /* 散热模式原始码 → 中文名（依据 Linux 内核 alienware-wmi 官方文档 + AWCC WMI 枚举）
     USTT = User Selectable Thermal Table（用户可选散热表），m15 R7 使用这一组 */
  var POWER_NAMES = {
    0x00: '自定义 / 手动',
    0x96: '安静（旧款）',
    0x97: '平衡（旧款）',
    0x98: '性能（旧款）',
    0x99: '全速（旧款）',
    0xA0: '平衡',
    0xA1: '平衡-性能',
    0xA2: '冷却',
    0xA3: '安静',
    0xA4: '性能',
    0xA5: '低功耗',
    0xAB: 'G 模式'
  };
  function powerName(raw) { return POWER_NAMES[raw] ? L(POWER_NAMES[raw]) : (L('档位 ') + raw); }

  /* ---------- 状态渲染 ---------- */
  /* 启动与状态栏设置：从 telemetry 的 settings 字段回显 */
  function renderAppSettings(st) {
    if (!st) return;
    setClass(E.swLaunch, 'launch', 'on', !!st.launchAtLogin);
    setClass(E.swMinimized, 'min', 'on', !!st.startMinimized);
    (E.tempSrcBtns || []).forEach(function (b) {
      setClass(b, 'tsrc' + b.dataset.source, 'active',
        parseInt(b.dataset.source, 10) === st.menuTempSource);
    });
  }

  function renderState(s) {
    if (!s) return;
    renderAppSettings(s.settings);

    // 连接状态
    var connOn = !!s.connected;
    if (lastClass.connOn !== connOn) {
      lastClass.connOn = connOn;
      E.connPill.className = 'conn-pill ' + (connOn ? 'on' : 'off');
    }
    setText(E.connText, 'conn', connOn
      ? (s.info.fans + ' FANS · ' + s.info.powers + ' MODES')
      : '驱动未连接');

    // 引擎主控：按钮与状态说明都取自真实运行状态 s.running
    var running = !!s.running;
    setText(E.btnEngine, 'engine', L(running ? '停用曲线' : '启用曲线'));
    setClass(E.btnEngine, 'engbtn', 'active', running);
    setClass(E.engineCenter, 'engcenter', 'running', running);
    setText(E.engineStateText, 'engstate', L(running
      ? '运行中 · 按当前曲线实时调节转速'
      : '未启用 · 风扇按开机 / BIOS 策略运转'));
    setText(E.engineMemText, 'engmem', L('已记住上次选择'));

    // 风扇
    var fans = s.fans || [];
    [0, 1].forEach(function (i) {
      var f = fans[i];
      setText(E['g' + i + 'rpm'], 'g' + i + 'rpm', f ? String(f.rpm) : '----');
      setText(E['g' + i + 'boost'], 'g' + i + 'boost', f ? f.boost + '%' : '--%');
      setText(E['g' + i + 'max'], 'g' + i + 'max', f ? 'MAX ' + f.maxRpm : 'MAX ----');
      var pct = f && f.maxRpm ? Math.min(100, f.rpm / f.maxRpm * 100) : 0;
      var w = pct.toFixed(0) + '%';
      if (lastAttr['g' + i + 'w'] !== w) {
        lastAttr['g' + i + 'w'] = w;
        E['g' + i + 'fill'].style.width = w;
      }
      if (f && f.maxRpm > 0 && lastAttr['g' + i + 'ticks'] !== f.maxRpm) {
        lastAttr['g' + i + 'ticks'] = f.maxRpm;
        var card = E['g' + i + 'fill'] && E['g' + i + 'fill'].closest('.gauge');
        var ticks = card ? card.querySelectorAll('.gauge-ticks span') : [];
        for (var k = 0; k < ticks.length; k++) {
          ticks[k].textContent = String(Math.round(f.maxRpm * k / Math.max(1, ticks.length - 1)));
        }
      }
    });

    // 温度：只改数值文本节点，不再 innerHTML 重建 <small>°C</small>
    var temps = s.temps || [];
    [0, 1].forEach(function (i) {
      var el = E['temp' + i];
      var v = temps[i];
      setText(E['tv' + i], 'tv' + i, v == null ? '--' : String(v));
      var lvl = v == null ? '' : (v >= 75 ? 'hot' : v >= 60 ? 'warm' : 'cool');
      ['cool', 'warm', 'hot'].forEach(function (c) {
        setClass(el, 'temp' + i, c, c === lvl);
      });
    });
    var hottest = temps.length ? Math.max.apply(null, temps) : null;
    setText(E.topTemp, 'topTemp', (hottest == null ? '--' : hottest) + '°C');

    // 模式 / 目标：拆成固定文本节点，避免 IH() 触发的全树 i18n apply
    setText(E.tModeName, 'tModeName', powerName(s.currentPower));
    setText(E.tModeHex, 'tModeHex', '0x' +
      (s.currentPower >>> 0).toString(16).toUpperCase().padStart(2, '0'));
    var maxRpm0 = fans.length && fans[0].maxRpm > 0 ? fans[0].maxRpm : 4800;
    var target = fans.length && fans[0].boost != null
      ? (fans[0].boost > 0 ? Math.round(fans[0].boost / 100 * maxRpm0) : fans[0].rpm)
      : null;
    setText(E.tTarget, 'tTarget', target == null ? '--' : target + ' RPM');

    // 多级档位高亮 + 按本机真实 MaxRPM 动态刷新预计转速
    var boost = fans.length && fans[0].boost != null ? fans[0].boost : -1;
    var boost1 = fans.length > 1 && fans[1].boost != null ? fans[1].boost : boost;
    var bothSame = (boost >= 0 && Math.abs(boost - boost1) <= 3);
    (E.steps || []).forEach(function (st) {
      var sp = parseInt(st.dataset.pct, 10);
      setClass(st, 'step' + sp, 'active', bothSame && Math.abs(sp - boost) <= 3);
      var rpmEl = st.querySelector('.step-rpm');
      if (rpmEl) setText(rpmEl, 'stepRpm' + sp, '≈ ' + Math.round(sp / 100 * maxRpm0) + ' RPM');
    });
    setText(E.levelCurrent, 'level', boost >= 0
      ? (fans.length >= 2 && boost !== boost1 ? ('CPU ' + boost + '% / GPU ' + boost1 + '%') : (boost + '%'))
      : '--');
    /* 独立双风扇定速滑块回显（拖动时不覆盖） */
    var nowMs = Date.now();
    [0, 1].forEach(function (fi) {
      var f = fans[fi];
      var sl = E['fan' + fi + 'FixSlider'];
      var vl = E['fan' + fi + 'FixVal'];
      if (sl && f && !fanFixDragging[fi] && nowMs > fanFixHoldUntil[fi]) {
        var bVal = Math.max(0, Math.min(100, f.boost));
        var estRpm = f.maxRpm > 0 ? Math.round(bVal / 100 * f.maxRpm) : 0;
        setSliderVisual(sl, bVal);
        setText(vl, 'fanFixVal' + fi, bVal + '%' + (estRpm > 0 ? (' · ≈ ' + estRpm + ' RPM') : ''));
      }
    });
    /* 曲线接管时给多级调节明确视觉提示 */
    setClass(E.levels, 'levels', 'auto-managed', running);

    // 曲线工作点：脏值检查 + 数值格式化，并显示双风扇各自 boost
    var cx = tx(hottest == null ? 30 : hottest).toFixed(1);
    var cy = ty(boost).toFixed(1);
    setAttr(E.cursorLine, 'cursorLine', 'x1', cx);
    setAttr(E.cursorLine, 'cursorLine', 'x2', cx);
    setAttr(E.cursorDot, 'cursorDot', 'cx', cx);
    setAttr(E.cursorDot, 'cursorDot', 'cy', cy);
    setText(E.roTemp, 'roTemp', temps.length >= 2
      ? ('CPU ' + temps[0] + '°C / GPU ' + temps[1] + '°C')
      : ((hottest == null ? '--' : hottest) + '°C'));
    setText(E.roBoost, 'roBoost', fans.length >= 2
      ? (fans[0].boost + '% / ' + fans[1].boost + '%')
      : (boost >= 0 ? boost + '%' : '--'));

    // 预设列表（仅在名称变化时重建，避免打断交互）
    if (s.activeName !== activeName) {
      activeName = s.activeName;
      loadCurveFromPresets(s.presets, s.activeName);
    }
    renderPresets(s.presets || [], s.activeName);

    // 模式列表
    if (s.currentPower !== lastPower || E.modeList.children.length === 0) {
      lastPower = s.currentPower;
      renderModes(s.powers || [], s.currentPower);
    }

    // G 模式开关（仅当 DOM 存在时更新）
    if (E.swGMode && s.currentGMode !== lastGMode) {
      lastGMode = s.currentGMode;
      E.swGMode.classList.toggle('on', !!s.currentGMode);
    }

    // 同步/独立模式按钮回显
    if (s.syncFans !== undefined) {
      var syncOn = !!s.syncFans;
      (E.fanSyncBtns || []).forEach(function (b) {
        setClass(b, 'fsync' + b.dataset.sync, 'active', (b.dataset.sync === '1') === syncOn);
      });
    }

    // AlienFX 灯光与键盘
    if (s.alienfx) renderAlienFX(s.alienfx);
  }

  function setSliderVisual(el, val) {
    if (!el) return;
    var pct = Math.max(0, Math.min(100, Number(val) || 0));
    el.value = String(pct);
    el.style.setProperty('--val', pct + '%');
  }

  function setAfxPill(pillEl, stateEl, key, cls, text) {
    if (!pillEl) return;
    if (lastClass[key] !== cls) {
      lastClass[key] = cls;
      pillEl.className = 'afx-pill ' + cls;
    }
    setText(stateEl, key + '_t', text);
  }

  function renderAlienFX(afx) {
    if (!afx || !E.afxKbSlider) return;
    var now = Date.now();

    // 设备状态条
    if (afx.keyboardConnected) {
      setAfxPill(E.afxKbPill, E.afxKbState, 'afxKbPill', 'ok', L('已连接'));
    } else if (afx.needsInputMonitoring) {
      setAfxPill(E.afxKbPill, E.afxKbState, 'afxKbPill', 'warn', L('需输入监控权限'));
    } else {
      setAfxPill(E.afxKbPill, E.afxKbState, 'afxKbPill', 'off', L('未连接'));
    }

    setAfxPill(E.afxChPill, E.afxChState, 'afxChPill',
      afx.chassisConnected ? 'ok' : 'off',
      L(afx.chassisConnected ? '已连接' : '未连接'));

    setAfxPill(E.afxHkPill, E.afxHkState, 'afxHkPill',
      afx.hotKeysRegistered ? 'ok' : 'warn',
      L(afx.hotKeysRegistered ? '已启用' : '未注册'));

    if (E.btnAfxPermInput) {
      var showPerm = !!afx.needsInputMonitoring;
      if (lastClass.afxShowPerm !== showPerm) {
        lastClass.afxShowPerm = showPerm;
        E.btnAfxPermInput.style.display = showPerm ? '' : 'none';
      }
    }

    // 亮度滑块与数字（拖动时不被 1Hz 遥测覆盖）
    if (!afxDraggingKb && now > afxDragKbUntil) {
      setText(E.afxKbVal, 'afxKbVal', String(afx.keyboardBrightness));
      setSliderVisual(E.afxKbSlider, afx.keyboardBrightness);
    }
    if (!afxDraggingCh && now > afxDragChUntil) {
      setText(E.afxChVal, 'afxChVal', String(afx.chassisBrightness));
      setSliderVisual(E.afxChSlider, afx.chassisBrightness);
    }
    setText(E.afxKbEff, 'afxKbEff', L('实际生效 ') + afx.effectiveKeyboard + '%');
    setText(E.afxChEff, 'afxChEff', L('实际生效 ') + afx.effectiveChassis + '%');

    // 5 组预设卡片
    setText(E.afxActiveProfile, 'afxActiveProfile', afxProfileLabel(afx.activeProfile));
    var profMap = {};
    (afx.profiles || []).forEach(function (p) { profMap[p.id] = p; });
    (E.afxPresetCards || []).forEach(function (card) {
      var pid = card.dataset.profile;
      setClass(card, 'afxPr_' + pid, 'active', afx.activeProfile === pid);
      var p = profMap[pid];
      var valEl = card.querySelector('[data-profile-val]');
      if (p && valEl) {
        setText(valEl, 'afxPrV_' + pid, L('键 ') + p.keyboard + '% · ' + L('机 ') + p.chassis + '%');
      }
    });

    // 自动化开关
    setClass(E.swAfxOffDisplay, 'afxOffDisp', 'on', !!afx.offWithDisplay);
    setClass(E.swAfxOffLocked, 'afxOffLock', 'on', !!afx.offWhileLocked);
    setClass(E.swAfxBattery, 'afxBatt', 'on', !!afx.batteryProfileEnabled);
    setText(E.afxBatteryDesc, 'afxBattDesc',
      L('电池档：键 ') + afx.batteryKeyboard + '% · ' + L('机 ') + afx.batteryChassis + '%');
    if (E.afxPowerTag) {
      setClass(E.afxPowerTag, 'afxPowBatt', 'batt', !!afx.onBattery);
      setText(E.afxPowerTag, 'afxPowTag', L(afx.onBattery ? '电池供电中' : '电源供电'));
    }

    // TouchGuard
    setClass(E.swAfxTouchGuard, 'afxTgSw', 'on', !!afx.touchGuardEnabled);
    var tgStatus = afx.touchGuardStatus || 'off';
    var tgNeedsPerm = (tgStatus === 'permission' || tgStatus === 'needs_permission');
    var tgText = tgStatus === 'active' ? L('保护中')
      : (tgNeedsPerm ? L('缺少权限') : (tgStatus === 'off' ? L('已停用') : L('待恢复')));
    var tgCls = tgStatus === 'active' ? 'ver-badge ok'
      : (tgStatus === 'off' ? 'ver-badge checking' : 'ver-badge warn');
    if (E.afxTgBadge) {
      if (lastClass.afxTgBadge !== tgCls) {
        lastClass.afxTgBadge = tgCls;
        E.afxTgBadge.className = tgCls;
      }
      setText(E.afxTgBadge, 'afxTgBadge', tgText);
    }
    var curInt = Number(afx.touchGuardInterval || 0.5);
    (E.afxTgIntervalBtns || []).forEach(function (b) {
      var v = parseFloat(b.dataset.interval);
      setClass(b, 'afxTgI_' + b.dataset.interval, 'active', Math.abs(v - curInt) < 0.05);
    });

    // 权限状态
    if (E.afxPermInp) {
      var ig = !!afx.inputMonitoringGranted;
      setText(E.afxPermInp, 'afxPermInp', L(ig ? '已授权' : '未授权'));
      setClass(E.afxPermInp, 'afxPermInpOk', 'ok', ig);
      setClass(E.afxPermInp, 'afxPermInpW', 'warn', !ig);
    }
    if (E.afxPermAcc) {
      var ag = !!afx.accessibilityGranted;
      setText(E.afxPermAcc, 'afxPermAcc', L(ag ? '已授权' : '未授权'));
      setClass(E.afxPermAcc, 'afxPermAccOk', 'ok', ag);
      setClass(E.afxPermAcc, 'afxPermAccW', 'warn', !ag);
    }
  }

  function tx(temp) {
    var t = Math.max(TEMP_MIN, Math.min(TEMP_MAX, temp));
    return (t - TEMP_MIN) / (TEMP_MAX - TEMP_MIN) * 1000;
  }
  function ty(boost) {
    var b = Math.max(0, Math.min(100, boost));
    return 300 - b / 100 * 300;
  }
  function invX(x) { return TEMP_MIN + x / 1000 * (TEMP_MAX - TEMP_MIN); }
  function invY(y) { return (300 - y) / 300 * 100; }

  /* ---------- 曲线 ---------- */
  function loadCurveFromPresets(presets, name) {
    var p = (presets || []).filter(function (x) { return x.name === name; })[0];
    if (!p || !p.points || p.points.length < 2) return;
    curvePoints = p.points.map(function (pair) { return { t: pair[0], b: pair[1] }; });
    drawCurve();
  }

  var pointEls = []; /* 控制点 circle 复用池，避免每次 innerHTML 重建 */
  function drawCurve() {
    var pts = curvePoints.slice().sort(function (a, b) { return a.t - b.t; });
    if (!pts.length) return;
    var d = pts.map(function (p, i) {
      return (i ? 'L' : 'M') + tx(p.t).toFixed(1) + ' ' + ty(p.b).toFixed(1);
    }).join(' ');
    setAttr(E.curvePath, 'curvePath', 'd', d);
    setAttr(E.curveArea, 'curveArea', 'd', d + ' L1000 300 L0 300 Z');

    var group = E.pointGroup;
    /* 数量变化时增删节点；拖动时只改属性，不触碰 DOM 结构 */
    while (pointEls.length < pts.length) {
      var c = document.createElementNS('http://www.w3.org/2000/svg', 'circle');
      group.appendChild(c);
      pointEls.push(c);
    }
    while (pointEls.length > pts.length) {
      group.removeChild(pointEls.pop());
    }
    pts.forEach(function (p, i) {
      var idx = curvePoints.indexOf(p);
      var c = pointEls[i];
      var isDrag = dragging === idx;
      setAttr(c, 'p' + i, 'cx', tx(p.t).toFixed(1));
      setAttr(c, 'p' + i, 'cy', ty(p.b).toFixed(1));
      /* r 固定，放大交给 CSS transform：避免拖动时写入几何属性触发重绘 */
      setAttr(c, 'p' + i, 'r', 7);
      var cls = 'ctrl-point' + (isDrag ? ' dragging' : '');
      if (c.getAttribute('class') !== cls) c.setAttribute('class', cls);
      if (c.dataset.idx !== String(idx)) c.dataset.idx = idx;
    });
  }
  /* mousemove 可能高达 120Hz，合并到每帧一次绘制 */
  function scheduleCurveDraw() {
    if (pendingCurveDraw) return;
    pendingCurveDraw = true;
    requestAnimationFrame(function () {
      pendingCurveDraw = false;
      drawCurve();
    });
  }

  function persistCurve() {
    return AF.call('setActivePreset', { preset: currentPresetDict() }).catch(toastErr);
  }

  function currentPresetDict() {
    return {
      name: activeName || '自定义',
      useCurve: true,
      fixedBoost: 0,
      powerRaw: 0,
      gmode: -1,
      points: curvePoints.map(function (p) {
        return [
          Math.max(TEMP_MIN, Math.min(TEMP_MAX, p.t)),
          Math.max(0, Math.min(100, p.b))
        ];
      })
    };
  }

  function initCurveEvents() {
    var stage = $('curveStage');

    function localPoint(e) {
      var r = stage.getBoundingClientRect();
      return { x: (e.clientX - r.left) / r.width * 1000, y: (e.clientY - r.top) / r.height * 300 };
    }

    stage.addEventListener('mousedown', function (e) {
      var c = e.target.closest ? e.target.closest('.ctrl-point') : null;
      if (!c) return;
      dragging = parseInt(c.dataset.idx, 10);
      drawCurve();
      e.preventDefault();
    });

    window.addEventListener('mousemove', function (e) {
      if (dragging < 0) return;
      var p = localPoint(e);
      curvePoints[dragging].t = Math.max(TEMP_MIN, Math.min(TEMP_MAX, Math.round(invX(p.x))));
      curvePoints[dragging].b = Math.max(0, Math.min(100, Math.round(invY(p.y))));
      scheduleCurveDraw();
    });

    function endDrag() {
      if (dragging < 0) return;
      dragging = -1;
      drawCurve();
      persistCurve();
      toast(L('曲线已保存，点「立即应用」生效'));
    }
    window.addEventListener('mouseup', endDrag);
    window.addEventListener('blur', endDrag);

    stage.addEventListener('dblclick', function (e) {
      var c = e.target.closest ? e.target.closest('.ctrl-point') : null;
      if (c) return;
      var p = localPoint(e);
      curvePoints.push({
        t: Math.max(TEMP_MIN, Math.min(TEMP_MAX, Math.round(invX(p.x)))),
        b: Math.max(0, Math.min(100, Math.round(invY(p.y))))
      });
      drawCurve();
      persistCurve();
      toast(L('曲线已保存，点「立即应用」生效'));
    });

    stage.addEventListener('contextmenu', function (e) {
      var c = e.target.closest ? e.target.closest('.ctrl-point') : null;
      if (!c) return;
      e.preventDefault();
      if (curvePoints.length <= 2) { toast(L('至少保留两个控制点')); return; }
      curvePoints.splice(parseInt(c.dataset.idx, 10), 1);
      drawCurve();
      persistCurve();
      toast(L('曲线已更新，点「立即应用」生效'));
    });
  }

  /* ---------- 渲染预设 ---------- */
  function renderPresets(presets, active) {
    var list = $('presetList');
    var sig = presets.map(function (p) { return p.name; }).join('|') + '::' + active;
    if (list.dataset.sig === sig) return;
    list.dataset.sig = sig;

    list.innerHTML = '';
    presets.forEach(function (p, i) {
      var card = document.createElement('div');
      card.className = 'preset-card' + (p.name === active ? ' active' : '');
      var mode = p.useCurve ? '温度曲线' : '固定 ' + p.fixedBoost + '%';
      IH(card,
        '<div class="preset-glyph">' + String(i + 1).padStart(2, '0') + '</div>' +
        '<div class="preset-info"><div class="preset-name">' + esc(p.name) + '</div>' +
        '<div class="preset-desc">' + mode + ' · ' + p.points.length + ' 个控制点</div></div>' +
        '<div class="preset-data">散热模式<br><b>' + (p.powerRaw >= 0 ? ('0x' + p.powerRaw.toString(16).toUpperCase().padStart(2, '0') + ' ' + esc(powerName(p.powerRaw))) : '保持') + '</b></div>' +
        '<div class="preset-btns">' +
        '<button class="btn-sm" data-act="load" data-name="' + esc(p.name) + '">载入</button>' +
        '<button class="btn-sm danger" data-act="del" data-name="' + esc(p.name) + '">删除</button>' +
        '</div>');
      list.appendChild(card);
    });
  }

  function renderModes(powers, current) {
    var box = $('modeList');
    box.innerHTML = '';
    powers.forEach(function (raw) {
      var row = document.createElement('div');
      row.className = 'mode-row' + (raw === current ? ' active' : '');
      row.dataset.raw = raw;
      var hex = '0x' + raw.toString(16).toUpperCase().padStart(2, '0');
      IH(row, '<span class="mode-hex">' + hex + '</span>' +
        '<span class="mode-name">' + esc(powerName(raw)) + '</span>' +
        '<span class="mode-note">' + (raw === current ? L('● 当前') : '') + '</span>');
      row.addEventListener('click', function () {
        AF.call('setPower', { raw: raw })
          .then(function (r) {
            if (r && r.data && r.data.curveStopped) {
              toast('已切到 ' + hex + '（' + powerName(raw) + '），曲线已停用由 BIOS 接管');
            } else {
              toast('已切到 ' + hex + '（' + powerName(raw) + '）');
            }
          })
          .catch(toastErr);
      });
      box.appendChild(row);
    });
    if (!powers.length) IH(box, '<div class="adv-desc">读取模式表失败。</div>');
  }

  function esc(s) {
    return String(s).replace(/[&<>"]/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c];
    });
  }

  /* ---------- 导航 ---------- */
  var navBtns = [], viewEls = [];
  function initNav() {
    navBtns = [].slice.call(document.querySelectorAll('.nav-item'));
    viewEls = [].slice.call(document.querySelectorAll('.view'));
    navBtns.forEach(function (btn) {
      btn.addEventListener('click', function () {
        for (var i = 0; i < navBtns.length; i++) navBtns[i].classList.remove('active');
        for (var j = 0; j < viewEls.length; j++) viewEls[j].classList.remove('active');
        btn.classList.add('active');
        $('view-' + btn.dataset.view).classList.add('active');
        E.main.scrollTop = 0;
      });
    });
  }

  /* ---------- 事件绑定 ---------- */
  function initEvents() {
    $('btnEngine').addEventListener('click', function () {
      var running = AF.lastState && AF.lastState.running;
      AF.call('engine', { op: running ? 'stop' : 'start' })
        .then(function () { toast(L(running ? '曲线已停用' : '曲线已启用')); })
        .catch(toastErr);
    });

    document.querySelectorAll('#stepGrid .step').forEach(function (st) {
      st.addEventListener('click', function () {
        var pct = parseInt(st.dataset.pct, 10);
        AF.call('setBoost', { index: -1, pct: pct })
          .then(function (r) {
            /* 原生层会先停曲线再下发，避免下一拍覆盖；这里给出明确反馈 */
            if (r && r.data && r.data.curveStopped) {
              toast(L('已切到手动档位，曲线已停用'));
            } else {
              toast(L('已下发 ') + pct + L('% 到两个风扇'));
            }
          })
          .catch(toastErr);
      });
    });

    $('btnCurveApply').addEventListener('click', function () {
      AF.call('engine', { op: 'apply' }).then(function () { toast(L('曲线已应用')); }).catch(toastErr);
    });

    $('btnPresetFromCurve').addEventListener('click', function () {
      showPresetPicker(function (name) {
        AF.call('activatePreset', { name: name }).then(function () { toast(L('已载入 ') + name); }).catch(toastErr);
      });
    });

    $('btnPresetReveal').addEventListener('click', function () {
      AF.call('revealConfig').catch(toastErr);
    });

    $('btnPresetReset').addEventListener('click', function () {
      if (!window.confirm(L('恢复内置预设？当前自定义预设会被覆盖。'))) return;
      AF.call('resetPresets').then(function () { toast(L('已恢复内置预设')); }).catch(toastErr);
    });

    $('presetList').addEventListener('click', function (e) {
      var b = e.target.closest('button[data-act]');
      if (!b) return;
      var name = b.dataset.name;
      if (b.dataset.act === 'load') {
        AF.call('activatePreset', { name: name }).then(function () { toast(L('已载入 ') + name); }).catch(toastErr);
      } else {
        if (!window.confirm(L('删除预设「') + name + L('」？'))) return;
        AF.call('deletePreset', { name: name }).then(function () { toast(L('已删除')); }).catch(toastErr);
      }
    });

    if ($('swGMode')) {
      $('swGMode').addEventListener('click', function () {
        var on = !$('swGMode').classList.contains('on');
        AF.call('setGMode', { on: on ? 1 : 0 })
          .then(function () { toast(L(on ? 'G 模式已开启' : 'G 模式已关闭')); })
          .catch(toastErr);
      });
    }

    $('btnEngineStop').addEventListener('click', function () {
      AF.call('engine', { op: 'stop' }).then(function () { toast(L('曲线已停用')); }).catch(toastErr);
    });

    $('btnRestoreBios').addEventListener('click', function () {
      if (!window.confirm(L('恢复 BIOS 控制？boost 将归 0。'))) return;
      AF.call('restoreBios').then(function () { toast(L('已交还 BIOS 控制')); }).catch(toastErr);
    });

    if ($('btnResetEC')) {
      $('btnResetEC').addEventListener('click', function () {
        if (!window.confirm(L('执行 EC 风扇复位（0xA3 → 0xA0）并交还 BIOS 控制？'))) return;
        AF.call('resetEC')
          .then(function () { toast(L('EC 风扇锁存已复位，已交还 BIOS 控制')); })
          .catch(toastErr);
      });
    }

    /* 独立双风扇定速滑块：拖动仅预览，松手(change)才写入 1 次 EC */
    [0, 1].forEach(function (fi) {
      var sl = E['fan' + fi + 'FixSlider'];
      var vl = E['fan' + fi + 'FixVal'];
      if (!sl) return;
      sl.addEventListener('pointerdown', function () { fanFixDragging[fi] = true; });
      sl.addEventListener('input', function () {
        var v = parseInt(this.value, 10);
        fanFixDragging[fi] = true;
        fanFixHoldUntil[fi] = Date.now() + 800;
        this.style.setProperty('--val', v + '%');
        var fans = (AF.lastState && AF.lastState.fans) || [];
        var maxR = fans[fi] && fans[fi].maxRpm > 0 ? fans[fi].maxRpm : (fi === 0 ? 3600 : 3400);
        setText(vl, 'fanFixVal' + fi, v + '% · ≈ ' + Math.round(v / 100 * maxR) + ' RPM');
      });
      sl.addEventListener('change', function () {
        var v = parseInt(this.value, 10);
        fanFixDragging[fi] = false;
        fanFixHoldUntil[fi] = Date.now() + 1200;
        AF.call('setBoost', { index: fi, pct: v })
          .then(function (r) {
            var label = fi === 0 ? 'FAN 0 (CPU)' : 'FAN 1 (GPU)';
            if (r && r.data && r.data.curveStopped) {
              toast(label + L(' 已定速 ') + v + L('%（曲线已停用，后台 0 写入）'));
            } else {
              toast(label + L(' 已定速 ') + v + '%');
            }
          }).catch(toastErr);
      });
    });

    $('rawRun').addEventListener('click', function () {
      var args = {
        com: parseNum($('rawCom').value), sub: parseNum($('rawSub').value),
        a1: parseNum($('rawA1').value), a2: parseNum($('rawA2').value)
      };
      AF.call('raw', args).then(function (r) {
        $('rawResult').innerHTML = 'WMAX(0x' + args.com.toString(16) + ', 0x' + args.sub.toString(16) +
          ', 0x' + args.a1.toString(16) + ', 0x' + args.a2.toString(16) + ') = <b>' +
          r.data.value + ' (' + r.data.hex + ')</b>';
      }).catch(toastErr);
    });

    $('paramInterval').addEventListener('input', function () {
      var v = parseFloat(this.value);
      $('outInterval').textContent = v.toFixed(1) + 's';
      $('annotInterval').textContent = v.toFixed(1);
      AF.call('setEngineParams', { interval: v }).catch(function () {});
    });
    $('paramStep').addEventListener('input', function () {
      var v = parseInt(this.value, 10);
      $('outStep').textContent = v + '%';
      $('annotStep').textContent = v;
      AF.call('setEngineParams', { maxStep: v }).catch(function () {});
    });

    document.querySelectorAll('#fanSyncSwitch .lang-opt').forEach(function (b) {
      b.addEventListener('click', function () {
        var on = b.dataset.sync === '1';
        AF.call('setEngineParams', { syncFans: on })
          .then(function () {
            (E.fanSyncBtns || []).forEach(function (x) {
              setClass(x, 'fsync' + x.dataset.sync, 'active', (x.dataset.sync === '1') === on);
            });
            toast(L(on ? '已切为双扇同步（按最高温，护硬件推荐）' : '已切为双扇独立控速'));
          }).catch(toastErr);
      });
    });

    $('btnRecheck').addEventListener('click', function () { loadDriverStatus(true); });

    /* 必须限定 #langSwitch：温度来源按钮也用 .lang-opt，误绑会在切换温度来源时把语言强切回中文 */
    document.querySelectorAll('#langSwitch .lang-opt').forEach(function (b) {
      b.addEventListener('click', function () {
        var lang = b.dataset.lang === 'en' ? 'en' : 'zh';
        AF.call('setLanguage', { language: lang })
          .then(function () { applyLanguage(lang); })
          .catch(toastErr);
      });
    });

    $('swLaunch').addEventListener('click', function () {
      var on = !$('swLaunch').classList.contains('on');
      AF.call('setLaunchAtLogin', { on: on })
        .then(function (r) {
          renderAppSettings(r.data);
          toast(L(on ? '已开启开机自启' : '已关闭开机自启'));
        }).catch(toastErr);
    });

    $('swMinimized').addEventListener('click', function () {
      var on = !$('swMinimized').classList.contains('on');
      AF.call('setStartMinimized', { on: on })
        .then(function (r) {
          renderAppSettings(r.data);
          toast(L(on ? '已开启启动最小化' : '已关闭启动最小化'));
        }).catch(toastErr);
    });

    document.querySelectorAll('#tempSourceSwitch .lang-opt').forEach(function (b) {
      b.addEventListener('click', function () {
        var src = parseInt(b.dataset.source, 10);
        AF.call('setMenuTempSource', { source: src })
          .then(function (r) {
            renderAppSettings(r.data);
            toast(L('状态栏温度已切换'));
          }).catch(toastErr);
      });
    });

    document.addEventListener('afstatus', function (e) {
      setStatus(e.detail.text, e.detail.warn);
    });

    /* ---------- AlienFX 灯光 / 键盘事件 ---------- */
    if (E.afxKbSlider) {
      E.afxKbSlider.addEventListener('pointerdown', function () { afxDraggingKb = true; });
      E.afxKbSlider.addEventListener('input', function () {
        var v = parseInt(this.value, 10);
        afxDraggingKb = true;
        afxDragKbUntil = Date.now() + 300;
        setText(E.afxKbVal, 'afxKbVal', String(v));
        this.style.setProperty('--val', v + '%');
        AF.call('afxSetKeyboard', { value: v, immediate: false }).catch(function () {});
      });
      E.afxKbSlider.addEventListener('change', function () {
        var v = parseInt(this.value, 10);
        afxDraggingKb = false;
        afxDragKbUntil = Date.now() + 250;
        AF.call('afxSetKeyboard', { value: v, immediate: true })
          .then(function (r) { if (r && r.data) renderAlienFX(r.data); })
          .catch(toastErr);
      });
    }

    if (E.afxChSlider) {
      E.afxChSlider.addEventListener('pointerdown', function () { afxDraggingCh = true; });
      E.afxChSlider.addEventListener('input', function () {
        var v = parseInt(this.value, 10);
        afxDraggingCh = true;
        afxDragChUntil = Date.now() + 300;
        setText(E.afxChVal, 'afxChVal', String(v));
        this.style.setProperty('--val', v + '%');
        AF.call('afxSetChassis', { value: v, immediate: false }).catch(function () {});
      });
      E.afxChSlider.addEventListener('change', function () {
        var v = parseInt(this.value, 10);
        afxDraggingCh = false;
        afxDragChUntil = Date.now() + 250;
        AF.call('afxSetChassis', { value: v, immediate: true })
          .then(function (r) { if (r && r.data) renderAlienFX(r.data); })
          .catch(toastErr);
      });
    }

    window.addEventListener('pointerup', function () {
      afxDraggingKb = false;
      afxDraggingCh = false;
      fanFixDragging[0] = false;
      fanFixDragging[1] = false;
    });

    if ($('afxPresetGrid')) {
      $('afxPresetGrid').addEventListener('click', function (e) {
        var saveBtn = e.target.closest('[data-save-profile]');
        if (saveBtn) {
          e.stopPropagation();
          var sp = saveBtn.dataset.saveProfile;
          AF.call('afxSaveProfile', { profile: sp })
            .then(function (r) {
              if (r && r.data) renderAlienFX(r.data);
              toast(L('已保存当前亮度到「') + afxProfileLabel(sp) + L('」'));
            }).catch(toastErr);
          return;
        }
        var card = e.target.closest('.afx-preset');
        if (!card) return;
        var pid = card.dataset.profile;
        afxDragKbUntil = 0;
        afxDragChUntil = 0;
        AF.call('afxApplyProfile', { profile: pid })
          .then(function (r) {
            if (r && r.data) renderAlienFX(r.data);
            toast(L('灯光场景已切为「') + afxProfileLabel(pid) + L('」'));
          }).catch(toastErr);
      });
    }

    if (E.swAfxOffDisplay) {
      E.swAfxOffDisplay.addEventListener('click', function () {
        var on = !E.swAfxOffDisplay.classList.contains('on');
        AF.call('afxSetOffWithDisplay', { on: on })
          .then(function (r) {
            if (r && r.data) renderAlienFX(r.data);
            toast(L(on ? '已开启息屏自动熄灯' : '已关闭息屏自动熄灯'));
          }).catch(toastErr);
      });
    }

    if (E.swAfxOffLocked) {
      E.swAfxOffLocked.addEventListener('click', function () {
        var on = !E.swAfxOffLocked.classList.contains('on');
        AF.call('afxSetOffWhileLocked', { on: on })
          .then(function (r) {
            if (r && r.data) renderAlienFX(r.data);
            toast(L(on ? '已开启锁屏自动熄灯' : '已关闭锁屏自动熄灯'));
          }).catch(toastErr);
      });
    }

    if (E.swAfxBattery) {
      E.swAfxBattery.addEventListener('click', function () {
        var on = !E.swAfxBattery.classList.contains('on');
        AF.call('afxSetBatteryProfile', { on: on })
          .then(function (r) {
            if (r && r.data) renderAlienFX(r.data);
            toast(L(on ? '已开启电池省电亮度' : '已关闭电池省电亮度'));
          }).catch(toastErr);
      });
    }

    if ($('btnAfxSaveBattery')) {
      $('btnAfxSaveBattery').addEventListener('click', function () {
        AF.call('afxSaveBatteryProfile', {})
          .then(function (r) {
            if (r && r.data) renderAlienFX(r.data);
            toast(L('已将当前亮度存为电池省电档'));
          }).catch(toastErr);
      });
    }

    if (E.swAfxTouchGuard) {
      E.swAfxTouchGuard.addEventListener('click', function () {
        var on = !E.swAfxTouchGuard.classList.contains('on');
        AF.call('afxSetTouchGuard', { on: on })
          .then(function (r) {
            if (r && r.data) {
              renderAlienFX(r.data);
              if (on && (r.data.touchGuardStatus === 'permission' || r.data.touchGuardStatus === 'needs_permission')) {
                toast(L('请在系统设置中授予辅助功能与输入监控权限'));
              } else {
                toast(L(on ? '打字防误触已开启' : '打字防误触已关闭'));
              }
            }
          }).catch(toastErr);
      });
    }

    document.querySelectorAll('#afxTgInterval .lang-opt').forEach(function (b) {
      b.addEventListener('click', function () {
        var iv = parseFloat(b.dataset.interval);
        AF.call('afxSetTouchGuardInterval', { interval: iv })
          .then(function (r) {
            if (r && r.data) renderAlienFX(r.data);
            toast(L('防误触延迟已设为 ') + iv.toFixed(1) + 's');
          }).catch(toastErr);
      });
    });

    if ($('btnAfxReconnect')) {
      $('btnAfxReconnect').addEventListener('click', function () {
        AF.call('afxReconnect', { interactive: true })
          .then(function (r) {
            if (r && r.data) renderAlienFX(r.data);
            toast(L('正在重新连接 AlienFX 灯光控制器…'));
          }).catch(toastErr);
      });
    }

    if (E.btnAfxPermInput) {
      E.btnAfxPermInput.addEventListener('click', function () {
        AF.call('afxReconnect', { interactive: true }).catch(toastErr);
      });
    }

    document.querySelectorAll('[data-open-privacy]').forEach(function (b) {
      b.addEventListener('click', function () {
        AF.call('afxOpenPrivacy', { pane: b.dataset.openPrivacy }).catch(toastErr);
      });
    });
  }

  function parseNum(s) {
    var v = parseInt(s, 0);
    return isNaN(v) ? 0 : v;
  }

  function showPresetPicker(cb) {
    var s = AF.lastState || {};
    var names = (s.presets || []).map(function (p) { return p.name; });
    var name = window.prompt(L('输入预设名称：\n已有：') + names.join(' / '), L(s.activeName || '自定义'));
    if (name) cb(name);
  }

  /* ---------- 驱动状态 ---------- */
  function setFlag(id, on) {
    var el = $(id);
    LZ(el, on ? '是' : '否');
    el.classList.toggle('ok', !!on);
    el.classList.toggle('warn', !on);
  }

  function renderDriverStatus(d) {
    if (!d) return;
    var good = !!d.compatible;
    var badge = $('bindBadge');
    LZ(badge, good ? '版本匹配' : '版本不匹配');
    badge.className = 'ver-badge ' + (good ? 'ok' : 'warn');

    LZ($('setAppVer'), 'v' + (d.appVersion || '--'));
    LZ($('setKextVer'), d.kextVersion ? 'v' + d.kextVersion : '—');
    LZ($('setReqVer'), 'v' + (d.requiredVersion || '--'));
    LZ($('footKextVer'), d.kextVersion ? 'v' + d.kextVersion : 'v?');
    LZ($('footAppVer'), 'v' + (d.appVersion || '?'));

    var hint = '驱动已就绪，可以正常使用。';
    if (!d.installed) hint = '驱动未安装：请先安装随附的 AlienFan.kext。';
    else if (!d.loaded) hint = '驱动已安装但内核未加载：重启或批准系统扩展后重试。';
    else if (!d.compatible) hint = '驱动版本过低或不兼容：请使用与本软件一同发布的驱动。';
    LZ($('bindHint'), hint);
    $('bindHint').className = 'set-hint ' + (good ? 'ok' : 'warn');

    setFlag('stInstalled', d.installed);
    setFlag('stLoaded', d.loaded);
    setFlag('stReady', d.readyInstances > 0);
    setFlag('stClient', d.userClient);

    LZ($('stRole'), d.role || '未知');
    LZ($('stDevice'), d.device || '—');
    LZ($('stSysid'), d.systemId >= 0 ? '0x' + (d.systemId >>> 0).toString(16).toUpperCase() : '—');
    LZ($('stCounts'), d.fanCount + ' / ' + d.sensorCount + ' / ' + d.powerCount);
    LZ($('stLive'), (d.boost >= 0 ? d.boost + '%' : '—') + ' / 0x' +
       ((d.mode >>> 0) & 0xff).toString(16).toUpperCase().padStart(2, '0'));
    LZ($('stDiag'), d.diag || '—');
    LZ($('repoUrl'), REPO_URL);
  }

  function loadDriverStatus(notify) {
    return AF.call('getDriverStatus').then(function (r) {
      driverStatus = r.data || {};
      renderDriverStatus(driverStatus);
      if (notify) toast(L('重新检测完成'));
    }).catch(function (e) {
      LZ($('bindHint'), '读取驱动诊断信息失败。');
      $('bindHint').className = 'set-hint warn';
      LZ($('bindBadge'), '失败');
      $('bindBadge').className = 'ver-badge warn';
      if (notify) toastErr(e);
    });
  }

  function syncLangButtons(lang) {
    document.querySelectorAll('#langSwitch .lang-opt').forEach(function (b) {
      b.classList.toggle('active', b.dataset.lang === lang);
    });
  }

  function applyLanguage(lang) {
    window.I18N.set(lang);
    syncLangButtons(lang);
    paintStatus();
    if (driverStatus) renderDriverStatus(driverStatus);
    /* 动态文本走脏值表，切换语言后必须清表并用最新 state 重写 */
    invalidateTextCache();
  }

  /* ---------- 状态条与提示 ---------- */
  var statusRenderer = null;
  function paintStatus() {
    if (!statusRenderer) return;
    var r = statusRenderer();
    $('statusText').textContent = r.text;
    $('statusbar').classList.toggle('warn', !!r.warn);
  }
  function setStatus(text, warn) {
    statusRenderer = function () { return { text: L(text), warn: !!warn }; };
    paintStatus();
  }
  function statusFromState(s) {
    statusRenderer = function () {
      return {
        text: s.connected
          ? L('已连接 · ') + s.info.fans + L(' 风扇 · ') + s.info.sensors +
            L(' 传感器 · ') + s.info.powers + L(' 档模式')
          : L(s.error || '驱动未连接'),
        warn: !s.connected
      };
    };
    paintStatus();
  }

  var toastTimer = null;
  function toast(text) {
    var el = $('toast');
    el.textContent = text;
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(function () { el.classList.remove('show'); }, 2200);
  }
  function toastErr(e) { toast(L('错误：') + L(e.message || '调用失败')); }

  /* ---------- 入场序列 ---------- */
  function revealAll() {
    var groups = document.querySelectorAll('.reveal');
    groups.forEach(function (el, i) {
      setTimeout(function () { el.classList.add('in'); }, 60 * (i % 6));
    });
  }

  /* ---------- 启动 ---------- */
  function cacheDom() {
    var ids = [
      'swLaunch', 'swMinimized', 'connPill', 'connText', 'btnEngine', 'engineCenter',
      'engineStateText', 'engineMemText', 'topTemp', 'tModeName', 'tModeHex', 'tTarget',
      'levelCurrent', 'cursorLine', 'cursorDot', 'roTemp', 'roBoost', 'curvePath',
      'curveArea', 'pointGroup', 'modeList', 'swGMode', 'main', 'presetList',
      'afxKbPill', 'afxKbState', 'afxChPill', 'afxChState', 'afxHkPill', 'afxHkState',
      'btnAfxPermInput', 'afxKbVal', 'afxKbEff', 'afxKbSlider', 'afxChVal', 'afxChEff',
      'afxChSlider', 'afxActiveProfile', 'swAfxOffDisplay', 'swAfxOffLocked', 'swAfxBattery',
      'afxBatteryDesc', 'afxPowerTag', 'swAfxTouchGuard', 'afxTgBadge', 'afxPermInp', 'afxPermAcc',
      'fan0FixSlider', 'fan0FixVal', 'fan1FixSlider', 'fan1FixVal'
    ];
    [0, 1].forEach(function (i) {
      ids.push('g' + i + 'rpm', 'g' + i + 'boost', 'g' + i + 'max', 'g' + i + 'fill');
      ids.push('temp' + i, 't' + i);
    });
    ids.forEach(function (id) { E[id] = $(id); });

    /* 温度数值节点：t0/t1 的子文本节点（保留 <small>°C</small> 结构） */
    E.tv0 = E.t0.firstChild;
    E.tv1 = E.t1.firstChild;
    E.steps = [].slice.call(document.querySelectorAll('#stepGrid .step'));
    E.levels = document.querySelector('#view-dashboard .levels');
    E.tempSrcBtns = [].slice.call(document.querySelectorAll('#tempSourceSwitch .lang-opt'));
    E.fanSyncBtns = [].slice.call(document.querySelectorAll('#fanSyncSwitch .lang-opt'));
    E.afxPresetCards = [].slice.call(document.querySelectorAll('#afxPresetGrid .afx-preset'));
    E.afxTgIntervalBtns = [].slice.call(document.querySelectorAll('#afxTgInterval .lang-opt'));
  }

  function init() {
    cacheDom();
    initNav();
    initCurveEvents();
    initEvents();
    AF.onState(renderState);
    AF.whenReady(function () {
      var s = AF.lastState;
      var lang = (s && s.language === 'en') ? 'en' : 'zh';
      window.I18N.set(lang);
      syncLangButtons(lang);
      loadDriverStatus(false);
      if (s) {
        statusFromState(s);
        $('paramInterval').value = s.interval;
        $('paramStep').value = s.maxStep;
        $('outInterval').textContent = Number(s.interval).toFixed(1) + 's';
        $('outStep').textContent = s.maxStep + '%';
        $('annotInterval').textContent = Number(s.interval).toFixed(1);
        $('annotStep').textContent = s.maxStep;
        loadCurveFromPresets(s.presets, s.activeName);
      }
      revealAll();
    });
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', init);
  else init();
})();
