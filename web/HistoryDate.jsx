import React,{useEffect,useId,useLayoutEffect,useRef,useState} from 'react';
import {createPortal} from 'react-dom';
import './HistoryDate.css';
import {invoke} from '@tauri-apps/api/core';
import {localDateKey,parseDay,normalizeRange,dayBounds,rangeLabel,compactRangeLabel,rangePart,heatLevel} from './HistoryRange.js';
export {localDateKey} from './HistoryRange.js';

const weekdays=['一','二','三','四','五','六','日'];
const names=['星期一','星期二','星期三','星期四','星期五','星期六','星期日'];
const fullDate=new Intl.DateTimeFormat('zh-CN',{dateStyle:'full'});
const date=(y,m,d)=>new Date(y,m,d,12);

const plus=(d,n)=>date(d.getFullYear(),d.getMonth(),d.getDate()+n);
const weekday=d=>(d.getDay()+6)%7;
function slide(d,n){
  const y=d.getFullYear(),m=d.getMonth()+n;
  return date(y,m,Math.min(d.getDate(),date(y,m+1,0).getDate()));
}
function CalendarIcon(){
  return <svg aria-hidden="true" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round"><rect x="4" y="6" width="16" height="14" rx="3"/><path d="M8 4v4m8-4v4M4 11h16"/></svg>;
}
function Chevron({next}){
  return <svg aria-hidden="true" width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round"><path d={next?'m9 6 6 6-6 6':'m15 6-6 6 6 6'}/></svg>;
}

export default function HistoryDate({value,onChange,filter='',epoch=0}){
  const [active,setActive]=useState(null),[pos,setPos]=useState(null);
  const [draft,setDraft]=useState(null),[anchor,setAnchor]=useState(null),[heat,setHeat]=useState(null);
  const trigger=useRef(null),pane=useRef(null),body=useRef(null),moveFocus=useRef(false),id=useId();
  const open=!!active,today=new Date(),todayKey=localDateKey(today);
  function show(){
    setDraft(value);setAnchor(null);setHeat(null);
    setActive(parseDay(value?.start)||date(today.getFullYear(),today.getMonth(),today.getDate()));
    moveFocus.current=true;
  }
  function close(restore=false){
    setActive(null);setPos(null);
    if(restore)trigger.current?.focus({preventScroll:true});
  }
  function commit(next){close(true);onChange(next);}
  function select(key){if(anchor){setDraft(normalizeRange(anchor,key));setAnchor(null);}else{setDraft(normalizeRange(key));setAnchor(key);}}
  function move(d,focus){moveFocus.current=focus;setActive(d);}
  useLayoutEffect(()=>{
    if(!open)return;
    let frame=0;
    function place(){
      const b=trigger.current.getBoundingClientRect(),margin=8,gap=5;
      const scroll=trigger.current.closest('.settings-scroll,.content')?.getBoundingClientRect();
      if(scroll&&(b.bottom<=scroll.top||b.top>=scroll.bottom)){close(true);return;}
      const h=body.current?.scrollHeight??280,top=Math.max(margin,scroll?.top??margin);
      const up=Math.max(0,b.top-top-gap),down=Math.max(0,window.innerHeight-b.bottom-margin-gap);
      const side=down>=h||down>=up?'down':'up',available=side==='down'?down:up;
      const width=Math.max(1,Math.min(338,window.innerWidth-margin*2));
      // Prefer below/above without scrolling. When neither side can fit,
      // slide the popup only as far upward as needed inside the window.
      const fallbackTop=Math.max(margin,Math.min(b.bottom+gap,window.innerHeight-margin-h-2));
      const next=available<h+2?{left:Math.max(margin,Math.min(b.left,window.innerWidth-margin-width)),width,top:fallbackTop,maxHeight:Math.max(1,window.innerHeight-fallbackTop-margin),origin:'top'}:
        {left:Math.max(margin,Math.min(b.left,window.innerWidth-margin-width)),width,maxHeight:available,
          ...(side==='down'?{top:b.bottom+gap,origin:'top'}:{bottom:window.innerHeight-b.top+gap,origin:'bottom'})};
      setPos(previous=>previous&&Object.keys(previous).length===Object.keys(next).length&&Object.keys(next).every(k=>previous[k]===next[k])?previous:next);
    }
    function schedule(){if(!frame)frame=requestAnimationFrame(()=>{frame=0;place();});}
    function scroll(event){
      if(!pane.current?.contains(event.target))schedule();
    }
    function outside(e){if(!pane.current?.contains(e.target)&&!trigger.current?.contains(e.target))close();}
    place();
    const observer=new ResizeObserver(schedule);
    if(body.current)observer.observe(body.current);
    document.addEventListener('pointerdown',outside);
    window.addEventListener('resize',schedule);
    window.addEventListener('scroll',scroll,true);
    return()=>{
      cancelAnimationFrame(frame);observer.disconnect();document.removeEventListener('pointerdown',outside);
      window.removeEventListener('resize',schedule);window.removeEventListener('scroll',scroll,true);
    };
  },[open]);
  useLayoutEffect(()=>{
    if(!pos||!active||!moveFocus.current)return;
    moveFocus.current=false;
    const cell=pane.current?.querySelector('button[data-roving="true"]');
    if(cell){cell.focus({preventScroll:true});cell.scrollIntoView({block:'nearest',inline:'nearest'});}
  },[pos,active]);
  function key(e){
    if(e.key==='Escape'){e.preventDefault();e.stopPropagation();close(true);return;}
    if(e.key==='Tab'){
      const list=[...pane.current.querySelectorAll('button:not(:disabled)')].filter(b=>b.tabIndex>=0);
      if((e.shiftKey&&e.target===list[0])||(!e.shiftKey&&e.target===list.at(-1))){
        e.preventDefault();close(true);
      }
      return;
    }
    const d=e.target.closest('[data-roving]')?active:null;
    if(!d)return;
    const shifted={ArrowLeft:()=>plus(d,-1),ArrowRight:()=>plus(d,1),ArrowUp:()=>plus(d,-7),ArrowDown:()=>plus(d,7),
      Home:()=>plus(d,-weekday(d)),End:()=>plus(d,6-weekday(d)),
      PageUp:()=>slide(d,e.shiftKey?-12:-1),PageDown:()=>slide(d,e.shiftKey?12:1)};
    if(!shifted[e.key])return;
    e.preventDefault();e.stopPropagation();move(shifted[e.key](),true);
  }
  const year=active?.getFullYear(),month=active?.getMonth();
  const start=open?plus(date(year,month,1),-weekday(date(year,month,1))):null;
  const caption=open?year+'年'+(month+1)+'月':'';
  const rowCount=open?Math.max(5,Math.ceil((weekday(date(year,month,1))+date(year,month+1,0).getDate())/7)):0;
  const firstDay=start?localDateKey(start):null;
  const heatKey=open?JSON.stringify([firstDay,filter,epoch,rowCount]):null;
  useEffect(()=>{
    if(!heatKey||!firstDay)return;
    let fresh=true;
    const d=parseDay(firstDay),days=Array.from({length:rowCount*7},(_,i)=>dayBounds(localDateKey(plus(d,i))));
    if(days.some(v=>!Number.isSafeInteger(v.from)||!Number.isSafeInteger(v.to)||v.to-v.from<72000||v.to-v.from>100800))return;
    invoke('history_day_counts',{query:{days,templateName:filter||null}}).then(values=>{
      if(fresh&&Array.isArray(values)&&values.length===rowCount*7&&values.every(v=>Number.isSafeInteger(v)&&v>=0))setHeat({key:heatKey,values});
    }).catch(()=>{});
    return()=>{fresh=false;};
  },[heatKey,firstDay,filter,rowCount]);
  const visibleHeat=heat?.key===heatKey?heat.values:null;
  return <div className="history-template history-date">
    <span>日期</span>
    <button type="button" ref={trigger} className="choice calendar-trigger" aria-haspopup="dialog" aria-expanded={open}
      aria-controls={open?id:undefined} aria-label={value?'筛选历史日期：'+rangeLabel(value):'筛选历史日期'}
      onClick={()=>open?close(true):show()}><span title={rangeLabel(value)}>{compactRangeLabel(value)}</span><CalendarIcon/></button>
    {open&&createPortal(<div ref={pane} id={id} role="dialog" aria-label="选择历史日期" onKeyDown={key}
      className="history-calendar" data-positioned={!!pos}
      style={pos?{...{left:pos.left,width:pos.width,top:pos.top,bottom:pos.bottom,maxHeight:pos.maxHeight},'--calendar-origin':pos.origin}:undefined}>
      <div className="history-calendar-inner" ref={body}>
        <div className="history-calendar-heading">
          <button type="button" aria-label="上个月" onClick={()=>move(slide(active,-1),false)}><Chevron/></button>
          <strong id={id+'-month'} aria-live="polite">{caption}</strong>
          <button type="button" aria-label="下个月" onClick={()=>move(slide(active,1),false)}><Chevron next/></button>
        </div>
        <div role="grid" aria-labelledby={id+'-month'} className="history-calendar-grid">
          <div role="row">{weekdays.map((name,i)=><span role="columnheader" aria-label={names[i]} key={name}>{name}</span>)}</div>
          {Array.from({length:rowCount},(_,row)=><div role="row" key={row}>
            {Array.from({length:7},(_,col)=>{
              const d=plus(start,row*7+col),key=localDateKey(d),part=rangePart(key,draft),selected=part!=='none',inMonth=d.getMonth()===month,focus=key===localDateKey(active),n=visibleHeat?.[row*7+col],count=Number.isSafeInteger(n)?'上传 '+n+' 次':'上传次数未知';
              return <div role="gridcell" key={key} aria-selected={selected} data-range={part}><button type="button" tabIndex={focus?0:-1}
                data-roving={focus} data-adjacent={!inMonth} data-selected={selected} data-range={part} data-date={key} data-heat={heatLevel(n)} data-count={count}
                aria-current={key===todayKey?'date':undefined} aria-label={fullDate.format(d)+'，'+count} onClick={()=>{select(key);move(d,true);}}>{d.getDate()}</button></div>;
            })}
          </div>)}
        </div>
        <div className="history-calendar-actions">
          <button type="button" disabled={!value&&!draft} onClick={()=>commit(null)}>清除</button>
          <button type="button" onClick={()=>commit(normalizeRange(todayKey))}>今天</button>
          <button type="button" className="calendar-apply" disabled={!draft} onClick={()=>commit(draft)}>确定</button>
        </div>
      </div>
    </div>,document.body)}
  </div>;
}
