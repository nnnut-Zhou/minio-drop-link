import React,{useEffect,useId,useLayoutEffect,useRef,useState,useSyncExternalStore} from 'react';
import {createPortal,flushSync} from 'react-dom';
import {invoke} from '@tauri-apps/api/core';
import './HistorySource.css';

const readableDate=(seconds)=>Number.isFinite(seconds)?new Date(seconds*1000).toLocaleString():null;
const checkLabels={available:'检查时可读',missing:'服务器未找到',unknown:'未能确认'};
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

function HistorySource({id}){
  const [open,setOpen]=useState(false);
  const [source,setSource]=useState({loading:true,path:null,error:false});
  const [revealing,setRevealing]=useState(false);
  const [message,setMessage]=useState('');
  const epoch=React.useRef(0);
  useEffect(()=>{
    if(!open)return;
    let current=true;
    invoke('history_source',{id}).then(path=>{
      if(current)setSource({loading:false,path:typeof path==='string'&&path?path:null,error:false});
    }).catch(()=>{
      if(current)setSource({loading:false,path:null,error:true});
    });
    return()=>{current=false;epoch.current+=1;};
  },[id,open]);
  async function reveal(){
    if(revealing)return;
    const attempt=epoch.current;
    setRevealing(true);setMessage('');
    try{await invoke('history_reveal_source',{id});}
    catch{if(epoch.current===attempt)setMessage('无法打开源文件位置。文件可能已移动、删除，或所在磁盘不可用。');}
    finally{if(epoch.current===attempt)setRevealing(false);}
  }
  return <details className="history-source" onToggle={event=>{
    const next=event.currentTarget.open;
    if(!next){epoch.current+=1;setSource({loading:true,path:null,error:false});setRevealing(false);setMessage('');}
    setOpen(next);
  }}>
    <summary>源文件位置</summary>
    {open&&<div className="history-source-content">
      {source.loading?<div role="status">正在读取位置…</div>:source.error?<div role="status">无法读取源文件位置。</div>:source.path?<>
        <bdi className="history-source-path" dir="ltr">{source.path}</bdi>
        <button type="button" disabled={revealing} onClick={reveal}>在文件资源管理器中显示</button>
      </>:<div role="status">这条记录没有保存源文件位置。</div>}
      {message&&<div role="status">{message}</div>}
    </div>}
  </details>;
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

function HistoryRow({IconButton,item,compact,discloseSummary,summaryOpen,flash,refresh}){
  const [checking,setChecking]=useState(false),[inline,setInline]=useState('');
  const hint=useId();
  const [context,setContext]=useState(null),focusFrom=useRef(null),revealLock=useRef(false);
  useEffect(()=>()=>{if(hintMenuOwner===hint)hintMenuOwner=null;},[hint]);
  const expired=item.expired||Number.isFinite(item.expiresAt)&&item.expiresAt<=Date.now()/1000;
  const expiry=readableDate(item.expiresAt);
  const check=item.check;
  async function copy(){
    setInline('');
    try{await invoke('history_copy',{id:item.id});flash('已复制');}
    catch(e){setInline(String(e));}
  }
  async function inspect(){
    if(checking)return;
    setInline('');setChecking(true);
    try{
      const outcome=await invoke('history_check',{id:item.id});
      setInline(outcome?.timeStatus==='expired'?'签名已过期，未发送下载请求。':
        outcome?.probe?.status==='partialContent'?'检查时可以读取。':
        outcome?.probe?.status==='okWithoutPartialContent'?'服务器返回 HTTP 200，未确认文件内容。':
        outcome?.probe?.status==='notFound'?'服务器未找到对象，或未透露它是否存在。':'未能确认是否可下载。');
      refresh();
    }catch(e){setInline(String(e));}
    finally{setChecking(false);}
  }
  function openContext(event,keyboard=false){
    if(event.target.closest('input,textarea,[contenteditable="true"],.history-source'))return;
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
  return <li className={discloseSummary?'history-row latest-compact':'history-row'}
    onContextMenu={event=>openContext(event)}
    onKeyDown={event=>{
      if(event.key==='ContextMenu'||event.key==='F10'&&event.shiftKey)openContext(event,true);
    }}
    onPointerMove={e=>{
      if(!e.currentTarget.contains(e.target))return; // portal events bubble through React, not this DOM row
      if(context||e.target.closest?.('.history-tools,.history-source,.history-feedback')){
        if(hintOwner===hint)clearHistoryHints();
        return;
      }
      showHistoryPointer(hint,e);
    }}
    onPointerLeave={()=>{if(hintOwner===hint)clearHistoryHints();}}>
    <div className="history-details">
      {name}
      {discloseSummary?<div className="recent-motion" data-home-motion="true" data-open={summaryOpen} inert={!summaryOpen?true:undefined} aria-hidden={!summaryOpen?true:undefined}>
        <div className="recent-motion-clip"><div className="recent-meta" data-home-natural="true">{metadata}</div></div>
      </div>:metadata}
      {!compact&&check&&<span>{checkLabels[check.status]||checkLabels.unknown} · {readableDate(check.checkedAt)}</span>}
      {!compact&&<HistorySource id={item.id}/>}
      {inline&&<span className="history-feedback" role="status">{inline}</span>}
    </div>
    <div className="history-tools">
      {!compact&&<IconButton className="tool" icon="verify" label="验证这条链接" disabled={checking} onClick={inspect}/>}
      <IconButton className="tool" icon="copy" label={expired?'签名已过期':'复制这条链接'} disabled={expired} onClick={copy}/>
    </div>
    {context&&<HistoryContextMenu key={`${context.x}:${context.y}`} id={item.id} point={context} close={closeContext} reveal={reveal}/>}
  </li>;
}

export function HistoryRows({IconButton,rows,flash,onRefresh,compact=false,discloseSummary=false,summaryOpen=false}){
  if(!rows.length)return null;
  return <ul className={'history-list'+(compact?' recent':'')} aria-label={compact?'最近完成':'已生成链接记录'}>
    {rows.map(item=><HistoryRow key={item.id} IconButton={IconButton} item={item} compact={compact} flash={flash} refresh={onRefresh} discloseSummary={discloseSummary} summaryOpen={summaryOpen}/>)}
  </ul>;
}

export function HistoryPage({Choice,IconButton,epoch,onRefresh,flash}){
  const [day,setDay]=useState(''),[filter,setFilter]=useState(''),[page,setPage]=useState(0);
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
      <label>日期<input type="date" value={day} onChange={e=>{setDay(e.target.value);setPage(0);}}/></label>
      <div className="history-template"><span>模板</span><Choice label="筛选历史模板" value={filter} options={filters} change={v=>{setFilter(v);setPage(0);}}/></div>
    </div>
    {loadError?<p role="alert" className="error">{loadError}</p>:!busy&&!result.records.length?(
      <p className="history-empty">{day||filter?'没有符合筛选的记录。':'还没有生成的链接。'}</p>
    ):null}
    <HistoryRows IconButton={IconButton} rows={result.records} flash={flash} onRefresh={onRefresh}/>
    {pages>1&&<nav className="history-pagination" aria-label="历史分页">
      <button type="button" disabled={busy||page===0} onClick={()=>setPage(n=>n-1)}>上一页</button>
      <span>{page+1} / {pages}</span>
      <button type="button" disabled={busy||page+1>=pages} onClick={()=>setPage(n=>n+1)}>下一页</button>
    </nav>}
  </div>;
}

