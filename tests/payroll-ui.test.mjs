import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {Window} from 'happy-dom';

test('payroll dialog gates the ledger, filters history and removes data when closed', async () => {
  const window = new Window();
  const {document} = window;
  document.body.innerHTML = '<dialog id="payrollDialog"><button data-payroll-close></button><div id="payrollBody"></div></dialog>';
  window.eval(readFileSync(new URL('../payroll.js',import.meta.url),'utf8'));
  const ops = [];
  const transport = async (action, body, token) => {
    ops.push({action, token});
    if (action === 'status') return {configured:true};
    if (action === 'unlock') return {token:'test-token'};
    if (action === 'read') return {revision:0,data:{people:[{id:'p',name:'Ted',active:true,entries:[
      {id:'e1',date:'2024-01-01',amount:50000,reason:'<script>private-note</script>'},
      {id:'e2',date:'2025-01-01',amount:53000},
      {id:'e3',date:'2099-01-01',amount:250.50,unit:'hourly'},
      {id:'e4',date:'2099-02-01',amount:275.55,unit:'hourly'}
    ]}]}};
    return {};
  };
  const body = document.getElementById('payrollBody');
  await window.TeamOpsPayroll.open(transport);
  assert.deepEqual(ops.map(x => x.action), ['status']);
  body.querySelector('input[name="password"]').value = 'test-only-password';
  body.querySelector('form').dispatchEvent(new window.Event('submit',{bubbles:true,cancelable:true}));
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(ops.find(x => x.action === 'read').token,'test-token');
  assert.match(body.querySelector('strong').textContent,/53,000/);
  assert.match(body.textContent,/\+6\.00%/);
  assert.match(body.textContent,/250\.5／小時/);
  assert.match(body.textContent,/計薪方式變更/);
  assert.match(body.textContent,/\+10\.00%/);
  const unit = body.querySelector('[name="unit"]');
  unit.value = 'hourly';
  unit.dispatchEvent(new window.Event('change',{bubbles:true}));
  assert.equal(body.querySelector('[name="amount"]').step,'0.01');
  assert.equal(body.querySelector('script'),null);
  const year = body.querySelector('[data-payroll-select="year"]');
  year.value = '2025';
  year.dispatchEvent(new window.Event('change',{bubbles:true}));
  assert.equal(body.querySelectorAll('tbody tr').length,1);
  assert.match(body.querySelector('tbody').textContent,/50,000/);
  window.TeamOpsPayroll.close();
  assert.equal(body.textContent,'');
  assert.deepEqual(ops.at(-1),{action:'lock',token:'test-token'});
  assert.equal(window.localStorage.length,0);
  assert.equal(window.sessionStorage.length,0);
  await window.happyDOM.close();
});
