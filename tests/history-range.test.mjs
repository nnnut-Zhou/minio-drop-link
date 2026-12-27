import test from 'node:test';
import assert from 'node:assert/strict';
import {localDateKey,parseDay,normalizeRange,rangeBounds,dayBounds,rangePart,heatLevel,rangeLabel,compactRangeLabel} from '../web/HistoryRange.js';

test('valid local dates and normalized inclusive range',()=>{
  assert.equal(localDateKey(new Date(2026,11,27,12)),'2026-12-27');
  assert.equal(parseDay('2026-02-29'),null);
  assert.equal(localDateKey(parseDay('2024-02-29')),'2024-02-29');
  assert.equal(normalizeRange('invalid'),null);
  assert.deepEqual(normalizeRange('2027-01-02','2026-12-30'),{start:'2026-12-30',end:'2027-01-02'});
  assert.deepEqual(normalizeRange('2026-12-27'),{start:'2026-12-27',end:'2026-12-27'});
  assert.deepEqual(rangeBounds(null),{});
  assert.equal(rangeLabel(null),'所有日期');
  assert.equal(compactRangeLabel(normalizeRange('2026-12-20','2026-12-24')),'12月20日 – 12月24日');
  assert.equal(compactRangeLabel(normalizeRange('2026-12-30','2027-01-02')),'2026-12-30 至 2027-01-02');
});
test('civil dates, time zones, DST and exclusive next midnight',()=>{
  const previous=process.env.TZ;
  try{
    process.env.TZ='America/New_York';
    for(const [day,hours] of [['2026-03-08',23],['2026-11-01',25]]){
      const b=dayBounds(day);assert.equal(b.to-b.from,hours*3600);
      assert.equal(new Date(b.from*1000).getHours(),0);
      assert.equal(new Date(b.to*1000).getHours(),0);
    }
    const spring=rangeBounds(normalizeRange('2026-03-09','2026-03-07'));
    assert.equal(spring.to-spring.from,71*3600);
    assert.equal(localDateKey(new Date(spring.from*1000)),'2026-03-07');
    assert.equal(localDateKey(new Date((spring.to-1)*1000)),'2026-03-09');
    assert.equal(localDateKey(new Date(spring.to*1000)),'2026-03-10');
    process.env.TZ='Asia/Shanghai';
    const cross=rangeBounds(normalizeRange('2026-12-31','2027-01-02'));
    assert.equal(cross.to-cross.from,72*3600);
    assert.equal(new Date(cross.from*1000).toISOString(),'2026-12-30T16:00:00.000Z');
    assert.equal(new Date(cross.to*1000).toISOString(),'2027-01-02T16:00:00.000Z');
  }finally{if(previous===undefined)delete process.env.TZ;else process.env.TZ=previous;}
});
test('range marks and exact activity bands are independent',()=>{
  const r=normalizeRange('2026-12-20','2026-12-24');
  assert.deepEqual(['2026-12-19','2026-12-20','2026-12-21','2026-12-24','2026-12-25'].map(d=>rangePart(d,r)),['none','start','middle','end','none']);
  assert.equal(rangePart('2026-12-27',normalizeRange('2026-12-27')),'single');
  assert.deepEqual([0,1,2,4,5,9,10,100,undefined,-1,1.1].map(heatLevel),['0','1','2','2','3','3','4','4','unknown','unknown','unknown']);
});
