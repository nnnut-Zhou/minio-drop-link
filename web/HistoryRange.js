const date=(y,m,d,h=12)=>new Date(y,m,d,h);
export const localDateKey=(d=new Date())=>[d.getFullYear(),d.getMonth()+1,d.getDate()].map((v,i)=>String(v).padStart(i?2:4,'0')).join('-');
export function parseDay(key){if(typeof key!=='string'||!/^\d{4}-\d{2}-\d{2}$/.test(key))return null;const [y,m,d]=key.split('-').map(Number),out=date(y,m-1,d);return localDateKey(out)===key?out:null;}
export function normalizeRange(start,end=start){return parseDay(start)&&parseDay(end)?{start:start<=end?start:end,end:start<=end?end:start}:null;}
export function rangeBounds(range){const r=range&&normalizeRange(range.start,range.end);if(!r)return {};const a=parseDay(r.start),b=parseDay(r.end);return {from:Math.floor(date(a.getFullYear(),a.getMonth(),a.getDate(),0).getTime()/1000),to:Math.floor(date(b.getFullYear(),b.getMonth(),b.getDate()+1,0).getTime()/1000)};}
export function dayBounds(day){return rangeBounds(normalizeRange(day));}
export function rangeLabel(r){return !r?'所有日期':r.start===r.end?r.start:r.start+' 至 '+r.end;}
export function compactRangeLabel(r){if(!r||r.start===r.end)return rangeLabel(r);if(r.start.slice(0,4)!==r.end.slice(0,4))return rangeLabel(r);const m=d=>Number(d.slice(5,7))+'月'+Number(d.slice(8,10))+'日';return m(r.start)+' – '+m(r.end);}
export function rangePart(day,r){return !r||day<r.start||day>r.end?'none':r.start===r.end?'single':day===r.start?'start':day===r.end?'end':'middle';}
export function heatLevel(n){return !Number.isSafeInteger(n)||n<0?'unknown':n===0?'0':n===1?'1':n<5?'2':n<10?'3':'4';}
