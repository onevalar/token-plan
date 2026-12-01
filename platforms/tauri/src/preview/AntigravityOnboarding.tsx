import {useEffect,useRef,useState} from 'react';
import {invoke} from '@tauri-apps/api/core';
import {Check} from 'lucide-react';
import {Button} from '../components/arc/button/button';
import {Input} from '../components/arc/input/input';
import {providerText} from '../providerText';
import type {Account,DesktopState,Send} from '../desktop';

type OAuthStartReply={sessionId:string;url:string;opened:boolean};
type OAuthPollReply={status:string;accountId?:string|null;error?:string|null;state:DesktopState};

export function AntigravityOnboarding({send,busy,language,targetId,onConnected}:{send:Send;busy:boolean;language:string;targetId?:string;onConnected?:(account:Account)=>void}) {
 const tr=(s:string)=>providerText(s,language);
 const [label,setLabel]=useState(''),[pending,setPending]=useState(false),[error,setError]=useState(''),[status,setStatus]=useState('');
 const [session,setSession]=useState<OAuthStartReply|null>(null),[copied,setCopied]=useState(false);
 const timer=useRef<ReturnType<typeof setInterval>|null>(null),polling=useRef(false),alive=useRef(true),activeSession=useRef<string|null>(null);
 const disabled=busy||pending;

 const stopTimer=()=>{if(timer.current){clearInterval(timer.current);timer.current=null;}};

 useEffect(()=>{
  alive.current=true;
  return ()=>{
   alive.current=false;
   stopTimer();
   if(activeSession.current)void invoke('antigravity_oauth_cancel',{sessionId:activeSession.current}).catch(()=>{});
  };
 },[]);

 const pollOnce=async(sessionId:string)=>{
  if(polling.current||!alive.current||activeSession.current!==sessionId)return;
  polling.current=true;
  try{
   const reply=await invoke<OAuthPollReply>('antigravity_oauth_poll',{sessionId});
   if(!alive.current||activeSession.current!==sessionId)return;
   if(reply.status==='pending')return;
   stopTimer();
   activeSession.current=null;
   setSession(null);
   if(reply.status==='completed'){
    setStatus(tr('Account connected.'));
    await send({method:'state'});
    const matched=reply.accountId?reply.state.accounts.find(a=>a.id===reply.accountId):reply.state.accounts.find(a=>a.family==='antigravity');
    if(matched)onConnected?.(matched);
   }else{
    setError(tr(reply.error||'Could not complete sign-in. Try again.'));
   }
  }catch{
   // Transient poll hiccup; keep polling while session lives.
  }finally{
   polling.current=false;
  }
 };

 const startSignIn=async()=>{
  if(disabled)return;
  setPending(true);setError('');setStatus('');setCopied(false);
  stopTimer();
  try{
   const started=await invoke<OAuthStartReply>('antigravity_oauth_start',{label,targetId:targetId??null});
   if(!alive.current)return;
   activeSession.current=started.sessionId;
   setSession(started);
   timer.current=setInterval(()=>void pollOnce(started.sessionId),1200);
  }catch{
   setError(tr('Could not start Google sign-in. Try again.'));
  }finally{
   setPending(false);
  }
 };

 const reopenBrowser=async()=>{
  if(!session||disabled)return;
  setPending(true);setError('');
  try{await invoke('antigravity_oauth_reopen',{url:session.url});}
  catch{setError(tr('Could not open the browser. Copy the sign-in link instead.'));}
  finally{setPending(false);}
 };

 const cancelSignIn=async()=>{
  stopTimer();
  const activeId=activeSession.current;
  activeSession.current=null;
  setSession(null);setError('');setStatus('');
  if(activeId)await invoke('antigravity_oauth_cancel',{sessionId:activeId}).catch(()=>{});
 };

 return <section className="account-onboarding" aria-label={tr('Connect Account')}>
  <p className="group-description">{tr(targetId?'Sign in to this Google account in your browser to restore quota updates.':'Sign in with a Google account in your browser to track it alongside your current login. Your active Antigravity session stays unchanged.')}</p>
  {!targetId&&!session&&<Input label={tr('Account Note (Optional)')} value={label} maxLength={120} disabled={disabled} onChange={e=>setLabel(e.target.value)}/>}
  {!session?<div className="onboarding-actions">
   <Button size="sm" variant="secondary" disabled={disabled} loading={pending} onClick={()=>void startSignIn()}>{tr(targetId?'Sign In with Google in Browser':'Add Google Account in Browser')}</Button>
  </div>:<ol className="login-steps"><li>
   <span>{tr(session.opened?'Choose your Google account in the browser window that opened and grant access.':'Your browser did not open automatically. Copy the sign-in link below and open it in your browser.')}</span>
   <div className="onboarding-actions">
    <Button size="sm" variant="ghost" disabled={disabled} onClick={()=>void navigator.clipboard.writeText(session.url).then(()=>setCopied(true))}>{copied?<><Check size={14}/>{tr('Copied')}</>:tr('Copy Sign-In Link')}</Button>
    <Button size="sm" variant="ghost" disabled={disabled} onClick={()=>void reopenBrowser()}>{tr('Reopen Browser')}</Button>
    <Button size="sm" variant="ghost" disabled={disabled} onClick={()=>void cancelSignIn()}>{tr('Cancel')}</Button>
   </div>
   <small>{tr('Waiting for browser authorization… This page updates automatically once finished.')}</small>
  </li></ol>}
  {status&&<p className="group-description" role="status">{status}</p>}
  {error&&<p className="inline-error" role="alert">{error}</p>}
 </section>;
}
