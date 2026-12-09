/* Payroll data and unlock tokens stay in this dialog's memory. */
globalThis.TeamOpsPayroll = (() => {
  const messages = {
    denied: '此帳號沒有私人薪資管理權限。', locked: '薪資管理已上鎖，請重新輸入薪資密碼。',
    retry: '嘗試次數過多，請於 15 分鐘後重試。', invalid: '驗證失敗，請確認密碼或設定／復原碼。',
    password: '薪資密碼至少 14 個字元，且不得超過 72 個 UTF-8 位元組。',
    duplicate: '同一天已有薪資紀錄。請確認日期，或使用該筆紀錄的「更正」。',
    input: '請確認日期、金額及欄位長度。', inactive: '請先重新啟用人員。',
    conflict: '資料已被更新，請重新整理薪資資料後再操作。'
  };
  const events = {
    setup:'初次設定', reset:'重設密碼', unlock:'解鎖', lock:'上鎖', read:'讀取薪資',
    add_person:'新增人員', set_active:'調整人員狀態', save_entry:'新增薪資', correct_entry:'更正歷史',
    audit:'檢視稽核', unlock_failed:'解鎖失敗', setup_failed:'初次設定驗證失敗', reset_failed:'重設驗證失敗'
  };
  const escape = value => String(value ?? '').replace(/[&<>"']/g, char =>
    ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'})[char]);
  const date = () => new Intl.DateTimeFormat('sv-SE', {timeZone:'Asia/Taipei'}).format(new Date());
  const money = value => value == null ? '—' : 'NT$ ' + new Intl.NumberFormat('zh-TW').format(value);
  const payUnit = entry => entry?.unit === 'hourly' ? 'hourly' : 'monthly';
  const unitLabel = unit => unit === 'hourly' ? '時薪' : '月薪';
  const rate = entry => entry ? money(entry.amount) + (payUnit(entry) === 'hourly' ? '／小時' : '／月') : '—';
  const difference = (before, after) => (Math.round(after * 100) - Math.round(before * 100)) / 100;
  const ordered = entries => [...entries].sort((a,b) => a.date.localeCompare(b.date));
  const changes = (before, after) => before == null ? '—' :
    (after > before ? '+' : '') + ((after-before)*100/before).toFixed(2) + '%';
  const timeout = 600_000;
  const dialog = document.getElementById('payrollDialog');
  const body = document.getElementById('payrollBody');
  let api, token, snapshot, selected, editing, configured, year, timer, deadline, touchedAt;
  let generation = 0, busy = false;

  function show(html) {
    body.innerHTML = html + '<p class="help" data-payroll-status role="status"></p>';
  }
  function message(text) {
    const status = body.querySelector('[data-payroll-status]');
    if (status) status.textContent = text;
  }
  async function call(action, payload = {}, key = token) {
    const start = generation;
    const result = await api(action, payload, key);
    if (result?.error) {
      if (start === generation && result.error === 'locked') end(false);
      throw Error(messages[result.error] || '薪資作業失敗，請稍後再試。');
    }
    return result;
  }
  function end(notify = true) {
    const key = token;
    generation++;
    busy = false;
    token = snapshot = selected = editing = null;
    clearTimeout(timer);
    body.replaceChildren();
    if (dialog.open) dialog.close();
    if (key && notify) api('lock', {}, key).catch(() => {});
  }
  function activity(event) {
    if (!token || !event.isTrusted) return;
    if (Date.now() >= deadline) return end();
    arm();
    if (Date.now() - touchedAt < 30_000) return;
    touchedAt = Date.now();
    const key = token;
    api('touch', {}, key).then(result => {
      if (token === key && result?.error) end(false);
    }).catch(() => {});
  }
  function arm() {
    clearTimeout(timer);
    deadline = Date.now() + timeout;
    timer = setTimeout(() => end(), timeout);
  }
  function credentials(mode = configured ? 'unlock' : 'setup') {
    const setup = mode === 'setup', reset = mode === 'reset';
    show(`<p class="help">${setup ? '輸入管理員提供的一次性設定碼，並設定獨立薪資密碼。' :
      reset ? '使用先前保存的復原碼設定新密碼。成功後會核發新復原碼，所有薪資工作階段會上鎖。' :
      '請輸入獨立薪資密碼。閒置 10 分鐘後會自動上鎖。'}</p>
      <form data-payroll-form="${mode}" autocomplete="off">
        ${setup || reset ? `<label>${setup ? '一次性設定碼' : '復原碼'}<input type="password" name="code" minlength="64" maxlength="64" required></label>` : ''}
        <label>${setup || reset ? '新薪資密碼' : '薪資密碼'}<input type="password" name="password"
          autocomplete="${setup || reset ? 'new-password' : 'current-password'}" required></label>
        ${setup || reset ? '<label>確認新薪資密碼<input type="password" name="confirmation" autocomplete="new-password" required></label>' : ''}
        <div class="row section-space"><button class="primary">${setup || reset ? '設定密碼' : '解鎖'}</button>
          ${setup ? '' : `<button type="button" data-payroll-action="${reset ? 'credentials' : 'reset'}">${reset ? '返回解鎖' : '忘記薪資密碼'}</button>`}
        </div></form>`);
  }
  function render() {
    if (!snapshot) return;
    const people = snapshot.data.people;
    const person = people.find(p => p.id === selected) || people[0];
    selected = person?.id;
    const entries = ordered(person?.entries || []);
    const current = entries.filter(e => e.date <= date()).at(-1);
    const years = [...new Set(entries.map(e => e.date.slice(0,4)))].reverse();
    const entry = entries.find(e => e.id === editing);
    const unit = payUnit(entry || current || entries.at(-1));
    show(`<div class="row">
      <label>薪資人員<select data-payroll-select="person">${people.map(p =>
        `<option value="${escape(p.id)}" ${p.id === selected ? 'selected' : ''}>${escape(p.name)}${p.active ? '' : '（停用）'}</option>`).join('')}</select></label>
      <button type="button" data-payroll-action="refresh">重新整理</button>
      <button type="button" data-payroll-action="audit">安全稽核</button>
    </div>
    <details class="section-space"><summary>新增薪資人員</summary>
      <form data-payroll-form="add_person"><label>姓名<input name="name" maxlength="100" required></label><button>新增</button></form>
    </details>
    ${person ? `<section class="section-space"><div class="row"><h3>${escape(person.name)} · ${current ? '目前' + unitLabel(payUnit(current)) : '目前薪資'}</h3>
      <strong>${rate(current)}</strong><button type="button" data-payroll-action="active">${person.active ? '停用' : '重新啟用'}</button></div>
      ${person.active ? `<details class="section-space" ${entry ? 'open' : ''}><summary>${entry ? '更正歷史紀錄' : '新增薪資紀錄'}</summary>
      <form data-payroll-form="save_entry" autocomplete="off"><div class="row">
        <label>生效日<input type="date" name="date" value="${escape(entry?.date || date())}" required></label>
        <label>計薪方式<select name="unit"><option value="monthly" ${unit === 'monthly' ? 'selected' : ''}>月薪</option><option value="hourly" ${unit === 'hourly' ? 'selected' : ''}>時薪</option></select></label>
        <label>金額（NT$）<input type="number" name="amount" min="${unit === 'hourly' ? '0.01' : '1'}" max="999999999" step="${unit === 'hourly' ? '0.01' : '1'}" value="${escape(entry?.amount)}" required></label>
      </div><p class="help" data-payroll-estimate></p>
      <label>原因<input name="reason" maxlength="200" value="${escape(entry?.reason)}"></label>
      <label>備註<textarea name="note" maxlength="2000">${escape(entry?.note)}</textarea></label>
      <div class="row section-space"><button class="primary">儲存</button>
      ${entry ? '<button type="button" data-payroll-action="cancel-edit">取消更正</button>' : ''}</div>
      </form></details>` : ''}
      <div class="section-space"><label>歷史年度<select data-payroll-select="year"><option value="">所有年度</option>
        ${years.map(y => `<option ${y === year ? 'selected' : ''}>${escape(y)}</option>`).join('')}</select></label></div>
      <div class="table-scroll section-space"><table><thead><tr><th>生效日</th><th>調整前</th><th>調整後</th><th>變動</th><th>原因與備註</th><th></th></tr></thead><tbody>
      ${entries.map((e,i) => {
        const before = entries[i-1];
        return (!year || e.date.startsWith(year)) ? `<tr><td>${escape(e.date)}${e.date > date() ? '（未生效）' : ''}</td>
          <td>${rate(before)}</td><td>${rate(e)}</td><td>${!before ? '起始' + unitLabel(payUnit(e)) : payUnit(before) !== payUnit(e) ? '計薪方式變更' : money(difference(before.amount,e.amount))+' · '+changes(before.amount,e.amount)}</td>
          <td>${escape(e.reason)}<br>${escape(e.note)}</td><td>${person.active ?
          `<button type="button" data-payroll-action="edit" data-entry="${escape(e.id)}">更正</button>` : ''}</td></tr>` : '';
      }).reverse().join('') || '<tr><td colspan="6">此年度尚無薪資紀錄。</td></tr>'}
      </tbody></table></div></section>` : ''}`);
    estimate();
  }
  function estimate() {
    const form = body.querySelector('[data-payroll-form="save_entry"]');
    if (!form || !snapshot) return;
    const values = new FormData(form);
    const entryDate = values.get('date'), amount = Number(values.get('amount'));
    const entries = snapshot.data.people.find(p => p.id === selected).entries;
    const before = ordered(entries).filter(e => e.id !== editing && e.date < entryDate).at(-1);
    const unit = values.get('unit');
    form.elements.amount.step = unit === 'hourly' ? '0.01' : '1';
    form.elements.amount.min = form.elements.amount.step;
    const delta = before ? difference(before.amount,amount) : 0;
    form.querySelector('[data-payroll-estimate]').textContent = entryDate && amount > 0
      ? !before ? '這筆生效日前沒有薪資紀錄。' : payUnit(before) !== unit ? '計薪方式變更，不計算變動百分比。' :
        `${unitLabel(unit)}差額 ${money(delta)}（${changes(before.amount,amount)}）${unit === 'monthly' ? ' · 12 個月年化差額 ' + money(delta*12) : ''}`
      : '';
  }
  async function perform(fn) {
    if (busy) return;
    busy = true;
    const start = generation;
    body.querySelectorAll('input,select,textarea,button').forEach(el => { el.disabled = true; });
    try { await fn(() => start === generation && dialog.open); }
    catch (error) { if (start === generation) message(error.message); }
    finally {
      if (start === generation) {
        busy = false;
        body.querySelectorAll('input,select,textarea,button').forEach(el => { el.disabled = false; });
      }
    }
  }
  async function refresh(alive) {
    const next = await call('read');
    if (alive()) { snapshot = next; render(); }
  }
  async function mutate(action, payload, alive) {
    const next = await call(action, {...payload, revision:snapshot.revision});
    if (alive()) { snapshot = next; editing = null; render(); message('已儲存。'); }
  }
  body.addEventListener('submit', event => {
    const form = event.target;
    if (!form.dataset.payrollForm) return;
    event.preventDefault();
    event.stopPropagation();
    const payload = Object.fromEntries(new FormData(form));
    const action = form.dataset.payrollForm;
    if (action === 'setup' || action === 'reset' || action === 'unlock') {
      if ('confirmation' in payload && payload.confirmation !== payload.password) return message('兩次輸入的密碼不同。');
      delete payload.confirmation;
      return perform(async alive => {
        const ownerApi = api;
        const pending = call(action, payload);
        form.reset();
        const result = await pending;
        if (!alive()) {
          if (result.token) ownerApi('lock', {}, result.token).catch(() => {});
          return;
        }
        if (result.recovery) {
          configured = true;
          show(`<p>請立即將新復原碼保存到密碼管理器。關閉後無法再次查看。</p>
            <label>復原碼<input readonly autocomplete="off" value="${escape(result.recovery)}"></label>
            <button type="button" data-payroll-action="credentials">已保存，返回解鎖</button>`);
        } else {
          token = result.token;
          touchedAt = Date.now();
          arm();
          await refresh(alive);
        }
      });
    }
    if (action === 'save_entry') {
      if (editing && !confirm('確定更正這筆歷史？後續紀錄的調整前金額與比例會重新計算。')) return;
      Object.assign(payload, {person:selected, entry:editing});
    }
    perform(alive => mutate(action, payload, alive));
  });
  body.addEventListener('click', event => {
    const button = event.target.closest('[data-payroll-action]');
    if (!button) return;
    switch (button.dataset.payrollAction) {
      case 'credentials': return credentials();
      case 'reset': return credentials('reset');
      case 'edit': editing = button.dataset.entry; return render();
      case 'cancel-edit': editing = null; return render();
      case 'refresh': return perform(refresh);
      case 'active': {
        const person = snapshot.data.people.find(p => p.id === selected);
        return perform(alive => mutate('set_active', {person:selected, active:!person.active}, alive));
      }
      case 'audit': return perform(async alive => {
        const result = await call('audit');
        if (alive()) show(`<button type="button" data-payroll-action="refresh">返回薪資名冊</button>
          <h3>安全稽核 · 最近 100 筆</h3><ul>${result.audit.map(row =>
            `<li>${escape(new Date(row.at).toLocaleString('zh-TW',{timeZone:'Asia/Taipei'}))} · ${escape(events[row.event] || row.event)}</li>`).join('')}</ul>`);
      });
    }
  });
  body.addEventListener('change', event => {
    if (event.target.name === 'unit') estimate();
    if (event.target.dataset.payrollSelect === 'person') {
      selected = event.target.value; year = ''; editing = null; render();
    }
    if (event.target.dataset.payrollSelect === 'year') { year = event.target.value; render(); }
  });
  body.addEventListener('input', estimate);
  for (const type of ['pointerdown','keydown','input','wheel']) dialog.addEventListener(type, activity);
  dialog.addEventListener('cancel', event => { event.preventDefault(); end(); });
  dialog.querySelector('[data-payroll-close]').addEventListener('click', () => end());
  window.addEventListener('pagehide', () => end());
  document.addEventListener('visibilitychange', () => {
    if (token && Date.now() >= deadline) end();
  });
  async function open(transport) {
    if (dialog.open) return;
    api = transport;
    year = '';
    dialog.showModal();
    show('<p>正在確認薪資管理權限…</p>');
    await perform(async alive => {
      const result = await call('status');
      if (alive()) { configured = result.configured; credentials(); }
    });
  }
  return {open, close:end, changes};
})();
