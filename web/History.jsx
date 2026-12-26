import React,{useEffect,useId,useLayoutEffect,useRef,useState,useSyncExternalStore} from 'react';
import {createPortal,flushSync} from 'react-dom';
import {invoke} from '@tauri-apps/api/core';
import './HistorySource.css';
import HistoryDate,{localDateKey} from './HistoryDate.jsx';

const readableDate=(seconds)=>Number.isFinite(seconds)?new Date(seconds*1000).toLocaleString():null;
const DEFAULT={records:[],templates:[],total:0,page:0,pageSize:50};
// One owner for all rendered history lists. Input selects a tooltip; window
// activation or programmatically restoring a previously focused row does not.
let hintOwner=null,heldFocus=null,lastPointer=null,hintMenuOwner=null;
const hintListeners=new Set();
function setHistoryHint(owner){
  if(owner===hintOwner)return;
  hintOwner=owner;
  for(const notify of hintListeners)notify();
}
function clearHistoryHints(){setHistoryHint(null);}
function suspendHistoryHints(){
  // A native handoff can briefly report <body> as the active element.
  // Keep the already parked filename instead of forgetting and reviving it.
  if(document.activeElement?.matches('.history-file-name'))heldFocus=document.activeElement;
  clearHistoryHints();
}
function watchHistoryHints(notify){
  if(!hintListeners.size){
    window.addEventListener('blur',suspendHistoryHints);
    window.addEventListener('scroll',clearHistoryHints,true);
    document.addEventListener('visibilitychange',visibilityChanged);
    document.addEventListener('pointerdown',rememberPointerDown,true);
    document.addEventListener('keydown',releaseHintFocus,true);
  }
  hintListeners.add(notify);
  return()=>{
    hintListeners.delete(notify);
    if(hintListeners.size)return;
    window.removeEventListener('blur',suspendHistoryHints);
    window.removeEventListener('scroll',clearHistoryHints,true);
    document.removeEventListener('visibilitychange',visibilityChanged);
    document.removeEventListener('pointerdown',rememberPointerDown,true);
    document.removeEventListener('keydown',releaseHintFocus,true);
    hintOwner=null;heldFocus=null;lastPointer=null;hintMenuOwner=null;
  };
}
function visibilityChanged(){if(document.hidden)suspendHistoryHints();}
function pointerPosition(event){return [event.screenX,event.screenY];}
function rememberPointerDown(event){lastPointer=pointerPosition(event);clearHistoryHints();}
function releaseHintFocus(event){if(event.key==='Tab')heldFocus=null;}
function showHistoryPointer(owner,event){
  if(event.pointerType==='touch'||document.hidden)return;
  // WebView2 sometimes re-delivers a stationary pointer one pixel away
  // after a menu or foreground change. Wait for purposeful displacement.
  const at=pointerPosition(event),changed=!lastPointer||Math.hypot(at[0]-lastPointer[0],at[1]-lastPointer[1])>=4;
  if(!changed)return;
  lastPointer=at;
  if(!hintMenuOwner)setHistoryHint(owner);
}
function restoreHistoryFocus(node){
  heldFocus=node;clearHistoryHints();
  node?.focus({preventScroll:true});
}

function dayBounds(day){
  if(!/^\d{4}-\d{2}-\d{2}$/.test(day))return {};
  const [year,month,date]=day.split('-').map(Number);
  const first=new Date(year,month-1,date);
  if(first.getFullYear()!==year||first.getMonth()!==month-1||first.getDate()!==date)return {};
  return {from:Math.floor(first.getTime()/1000),to:Math.floor(new Date(year,month-1,date+1).getTime()/1000)};
}

function HistoryFileName({item,hint}){
  const element=useRef(null),bubble=useRef(null),lastPath=useRef(null);
  const [path,setPath]=useState(null),[position,setPosition]=useState(null);
  const active=useSyncExternalStore(watchHistoryHints,()=>hintOwner===hint);
  useEffect(()=>()=>{if(hintOwner===hint)clearHistoryHints();},[hint]);
  useEffect(()=>{
    if(!active){setPath(null);setPosition(null);return;}
    let current=true;
    const show=()=>{
      if(lastPath.current?.id===item.id){setPath(lastPath.current.value);return;}
      invoke('history_source',{id:item.id}).then(value=>{
        if(!current)return;
        const localPath=typeof value==='string'&&value?value:null;
        lastPath.current={id:item.id,value:localPath};setPath(localPath);
      }).catch(()=>{});
    };
    const timer=window.setTimeout(show,document.activeElement===element.current?0:190);
    return()=>{current=false;clearTimeout(timer);};
  },[active,item.id]);
  useLayoutEffect(()=>{
    if(!active||!path||!element.current||!bubble.current)return;
    const place=()=>{
      const name=element.current?.getBoundingClientRect(),box=bubble.current?.getBoundingClientRect();
      if(!name||!box)return;
      const gap=6,pad=8;
      const left=Math.max(pad,Math.min(name.left,window.innerWidth-box.width-pad));
      const preferred=name.bottom+gap+box.height<=window.innerHeight-pad?name.bottom+gap:name.top-box.height-gap;
      const top=Math.max(pad,Math.min(preferred,window.innerHeight-box.height-pad));
      setPosition(old=>old?.left===left&&old?.top===top?old:{left,top});
    };
    place();
    window.addEventListener('resize',place);
    window.addEventListener('scroll',place,true);
    return()=>{window.removeEventListener('resize',place);window.removeEventListener('scroll',place,true);};
  },[active,path,item.id]);
  return <><strong className="history-file-name" ref={element} tabIndex={0} aria-haspopup="menu"
    aria-describedby={active&&path?hint:undefined} onFocus={event=>{
      if(event.currentTarget!==heldFocus&&!document.hidden&&!hintMenuOwner)setHistoryHint(hint);
    }}
    onBlur={()=>{if(hintOwner===hint)clearHistoryHints();}}
    onKeyDown={e=>{if(e.key==='Escape'&&active){e.preventDefault();e.stopPropagation();clearHistoryHints();}}}>{item.fileName}</strong>
    {active&&path&&createPortal(<div id={hint} className="history-path-tooltip" role="tooltip" ref={bubble}
      style={position||{visibility:'hidden'}}><bdi dir="ltr">{path}</bdi></div>,document.body)}
  </>;
}

function HistoryContextMenu({id,point,close,reveal}){
  const menu=useRef(null),action=useRef(null),focused=useRef(false);
  const [position,setPosition]=useState(null),[availability,setAvailability]=useState('pending');
  useLayoutEffect(()=>{
    const place=()=>{
      const rect=menu.current?.getBoundingClientRect();
      if(!rect)return;
      const pad=8;
      setPosition({left:Math.max(pad,Math.min(point.x,window.innerWidth-rect.width-pad)),
        top:Math.max(pad,Math.min(point.y,window.innerHeight-rect.height-pad))});
    };
    place();
    window.addEventListener('resize',place);
    return()=>window.removeEventListener('resize',place);
  },[point]);
  useLayoutEffect(()=>{
    if(position&&!focused.current){focused.current=true;action.current?.focus({preventScroll:true});}
  },[position]);
  useEffect(()=>{
    let fresh=true;
    // Keep only availability for the menu, not the source path it probes.
    invoke('history_source',{id}).then(path=>{
      if(fresh)setAvailability(typeof path==='string'&&path?'available':'missing');
    }).catch(()=>{if(fresh)setAvailability('unavailable');});
    function dismiss(e){if(!menu.current?.contains(e.target))close(false);}
    function blur(){close(false);}
    document.addEventListener('pointerdown',dismiss,true);
    document.addEventListener('focusin',dismiss,true);
    window.addEventListener('blur',blur);
    return()=>{
      fresh=false;
      document.removeEventListener('pointerdown',dismiss,true);
      document.removeEventListener('focusin',dismiss,true);
      window.removeEventListener('blur',blur);
    };
  },[id,point]);
  return createPortal(<div ref={menu} className="history-context" role="menu" aria-label="记录操作"
      style={position||{visibility:'hidden'}} onContextMenu={event=>{event.preventDefault();event.stopPropagation();}}
      onKeyDown={event=>{
        if(event.key==='Escape'||event.key==='Tab'){
          event.preventDefault();event.stopPropagation();close(true);
        }else if(['ArrowUp','ArrowDown','Home','End'].includes(event.key)){
          event.preventDefault();action.current?.focus();
        }else if(event.key==='ContextMenu'||event.key==='F10'&&event.shiftKey){
          event.preventDefault();event.stopPropagation();
        }
      }}>
    <button ref={action} role="menuitem" type="button" aria-disabled={availability!=='available'}
      title={availability==='missing'?'这条记录没有保存源文件位置。':availability==='unavailable'?'无法读取源文件位置。':undefined}
      onClick={()=>{if(availability==='available')reveal();}}>
      <svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.65" strokeLinecap="round" strokeLinejoin="round"><path d="M3 7h7l2 2h9v10H3z"/></svg>
      在目录中显示
    </button>
  </div>,document.body);
}

function HistoryRow({IconButton,item,compact,flash}){
  const [checking,setChecking]=useState(false),[inline,setInline]=useState(''),[copied,setCopied]=useState(false);
  const copyEpoch=useRef(0),copyTimer=useRef(null);
  const hint=useId();
  const [context,setContext]=useState(null),focusFrom=useRef(null),revealLock=useRef(false),checkEpoch=useRef(0);
  useEffect(()=>()=>{checkEpoch.current++;copyEpoch.current++;clearTimeout(copyTimer.current);},[]);
  useEffect(()=>()=>{if(hintMenuOwner===hint)hintMenuOwner=null;},[hint]);
  const expired=item.expired||Number.isFinite(item.expiresAt)&&item.expiresAt<=Date.now()/1000;
  const expiry=readableDate(item.expiresAt);
  async function copy(){
    const generation=++copyEpoch.current;
    clearTimeout(copyTimer.current);setCopied(false);setInline('');
    try{
      await invoke('history_copy',{id:item.id});
      if(generation!==copyEpoch.current)return;
      flash('已复制');
      if(compact){
        setCopied(true);
        copyTimer.current=setTimeout(()=>{if(generation===copyEpoch.current)setCopied(false);},700);
      }
    }catch(e){if(generation===copyEpoch.current)setInline(String(e));}
  }
  async function inspect(){
    if(checking)return;
    const generation=++checkEpoch.current;
    setInline('');setChecking(true);
    try{
      const outcome=await invoke('history_check',{id:item.id});
      if(checkEpoch.current!==generation)return;
      flash(outcome?.timeStatus==='expired'?'签名已过期，未发送下载请求。':
        outcome?.probe?.status==='partialContent'?'检查时链接可读取':
        outcome?.probe?.status==='okWithoutPartialContent'?'服务器响应正常，但未确认文件可读取。':
        outcome?.probe?.status==='notFound'?'对象未找到，或服务器未公开其状态。':'未能确认是否可下载。',3200);
    }catch{
      if(checkEpoch.current===generation)flash('检查链接时出错，未能确认是否可下载。',3200);
    }finally{if(checkEpoch.current===generation)setChecking(false);}
  }
  function openContext(event,keyboard=false){
    if(event.target.closest('input,textarea,[contenteditable="true"]'))return;
    event.preventDefault();event.stopPropagation();
    hintMenuOwner=hint;clearHistoryHints();
    const row=event.currentTarget,name=row.querySelector('.history-file-name');
    const box=name?.getBoundingClientRect()||row.getBoundingClientRect();
    focusFrom.current=row.contains(document.activeElement)?document.activeElement:name;
    setContext(keyboard||!event.clientX&&!event.clientY
      ?{x:box.left+4,y:box.bottom+4}:{x:event.clientX,y:event.clientY});
  }
  function closeContext(restore){
    if(hintMenuOwner===hint)hintMenuOwner=null;
    setContext(null);
    if(restore)restoreHistoryFocus(focusFrom.current);
  }
  async function reveal(){
    if(revealLock.current)return;
    flushSync(()=>{closeContext(true);setInline('');});revealLock.current=true;
    try{await invoke('history_reveal_source',{id:item.id});}
    catch{setInline('无法打开源文件位置，原文件可能已移动或删除。');}
    finally{revealLock.current=false;}
  }
  const name=<HistoryFileName item={item} hint={hint}/>;
  const metadata=<>
    <span title={(item.templateName||'未命名模板')+' · '+(readableDate(item.completedAt)||'')}>{item.templateName||'未命名模板'}<span aria-hidden="true"> · </span>{readableDate(item.completedAt)}</span>
    {expiry?<span title={(expired?'已过期：':'预计最晚到期：')+expiry} className={expired?'expired':''}>{(expired?'已过期：':'预计最晚到期：')+expiry}</span>
      :<span role="note" aria-label="到期时间未知">到期时间未知</span>}
  </>;
  return <li className={compact?'history-row latest-compact':'history-row'} data-record-id={item.id}
    onContextMenu={event=>openContext(event)}
    onKeyDown={event=>{
      if(event.key==='ContextMenu'||event.key==='F10'&&event.shiftKey)openContext(event,true);
    }}
    onPointerMove={e=>{
      if(!e.currentTarget.contains(e.target))return; // portal events bubble through React, not this DOM row
      if(context||e.target.closest?.('.history-tools,.history-feedback')){
        if(hintOwner===hint)clearHistoryHints();
        return;
      }
      showHistoryPointer(hint,e);
    }}
    onPointerLeave={()=>{if(hintOwner===hint)clearHistoryHints();}}>
    <div className="history-details">
      {name}
      {!compact&&metadata}
      {inline&&<span className="history-feedback" role="status">{inline}</span>}
    </div>
    <div className="history-tools">
      {!compact&&<IconButton className="tool" icon="verify" label="验证这条链接" disabled={checking} onClick={inspect}/>}
      <IconButton className="tool" icon={copied&&!expired?'check':'copy'} data-copied={copied&&!expired} label={expired?'签名已过期':'复制这条链接'} title={expired?'签名已过期':copied?'已复制':'复制这条链接'} disabled={expired} onClick={copy}/>
    </div>
    {context&&<HistoryContextMenu key={`${context.x}:${context.y}`} id={item.id} point={context} close={closeContext} reveal={reveal}/>}
  </li>;
}

export function HistoryRows({IconButton,rows,flash,compact=false,arrivals=[],arriveAtTop=false}){
  const list=useRef(null),previous=useRef(null),lastArrivals=useRef(null);
  useLayoutEffect(()=>{
    if(!compact)return;
    if(!list.current){previous.current=new Map();return;}
    const node=list.current;
    const current=new Map(Array.from(node.children).map(row=>[row.dataset.recordId,row.offsetTop]));
    const prior=previous.current;previous.current=current;
    if(lastArrivals.current===arrivals)return;
    lastArrivals.current=arrivals;
    if(!prior||!arrivals.length||matchMedia('(prefers-reduced-motion: reduce)').matches)return;
    const inserted=new Set(arrivals),scroll=node.parentElement;
    const scrolled=!arriveAtTop;
    // Preserve a reader browsing older results; at the top, show the new record.
    if(!scrolled)scroll.scrollTop=0;
    for(const row of node.children){
      const y=current.get(row.dataset.recordId),old=prior.get(row.dataset.recordId);
      if(y>scroll.scrollTop+scroll.clientHeight+38||y+row.offsetHeight<scroll.scrollTop-38)continue;
      const visual=row.getBoundingClientRect().top;
      for(const animation of row.getAnimations())if(animation.id.startsWith('home-record-'))animation.cancel();
      const ongoing=visual-row.getBoundingClientRect().top;
      if(inserted.has(row.dataset.recordId)){
        const animation=row.animate([
          {transform:'translateY(-9px) scale(.96,.70)',opacity:.45,offset:0},
          {transform:'translateY(1px) scale(1.015,1.045)',opacity:1,offset:.58},
          {transform:'translateY(0) scale(.996,.985)',offset:.82},
          {transform:'none',opacity:1,offset:1}
        ],{duration:320,easing:'cubic-bezier(.21,.78,.29,1)'});animation.id='home-record-enter';
      }else if(old!==undefined&&!scrolled&&old!==y){
        const animation=row.animate([{transform:'translateY('+Math.max(-80,Math.min(80,old-y+ongoing))+'px)'},{transform:'none'}],
          {duration:270,easing:'cubic-bezier(.22,.68,.24,1)'});animation.id='home-record-shift';
      }
    }
  });
  if(!rows.length)return null;
  return <ul ref={list} className={'history-list'+(compact?' recent':'')} aria-label={compact?'首页已完成':'已生成链接记录'}>
    {rows.map(item=><HistoryRow key={item.id} IconButton={IconButton} item={item} compact={compact} flash={flash}/>)}
  </ul>;
}

export function HistoryPage({Choice,IconButton,epoch,flash}){
  const [day,setDay]=useState(localDateKey),[filter,setFilter]=useState(''),[page,setPage]=useState(0);
  const [result,setResult]=useState(DEFAULT),[loadError,setLoadError]=useState(''),[busy,setBusy]=useState(true);
  const [,updateClock]=useState(0);
  useEffect(()=>{
    const timer=setInterval(()=>updateClock(n=>n+1),60000);
    return()=>clearInterval(timer);
  },[]);
  useEffect(()=>{
    let fresh=true;setBusy(true);setLoadError('');
    invoke('history_list',{query:{...dayBounds(day),templateName:filter||null,page}}).then(data=>{
      if(fresh)setResult(data);
    }).catch(e=>{if(fresh)setLoadError(String(e));})
      .finally(()=>{if(fresh)setBusy(false);});
    return()=>{fresh=false;};
  },[day,filter,page,epoch]);
  const filters=[{label:'所有模板',value:''},...(result.templates||[]).map(entry=>({label:entry,value:entry}))];
  if(filter&&!filters.some(entry=>entry.value===filter))filters.push({label:filter,value:filter});
  const pages=Math.max(1,Math.ceil(result.total/result.pageSize));
  return <div className="history-page">
    <div className="history-filters">
      <HistoryDate value={day} onChange={v=>{setDay(v);setPage(0);}}/>
      <div className="history-template"><span>模板</span><Choice label="筛选历史模板" value={filter} options={filters} change={v=>{setFilter(v);setPage(0);}}/></div>
    </div>
    {loadError?<p role="alert" className="error">{loadError}</p>:!busy&&!result.records.length?(
      <p className="history-empty">{day||filter?'没有符合筛选的记录。':'还没有生成的链接。'}</p>
    ):null}
    <HistoryRows IconButton={IconButton} rows={result.records} flash={flash}/>
    {pages>1&&<nav className="history-pagination" aria-label="历史分页">
      <button type="button" disabled={busy||page===0} onClick={()=>setPage(n=>n-1)}>上一页</button>
      <span>{page+1} / {pages}</span>
      <button type="button" disabled={busy||page+1>=pages} onClick={()=>setPage(n=>n+1)}>下一页</button>
    </nav>}
  </div>;
}

