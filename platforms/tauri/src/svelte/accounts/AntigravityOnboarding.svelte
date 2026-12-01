<script lang="ts">
 import {onDestroy} from 'svelte';
 import {invoke} from '@tauri-apps/api/core';
 import {Check} from '@lucide/svelte';
 import {Button} from '@valar/svelte-ui/button';
 import InputField from '../settings/InputField.svelte';
 import {providerText} from '../../providerText';
 import type {Account, DesktopState, Send} from '../../desktop';

 type OAuthStartReply = {sessionId: string; url: string; opened: boolean};
 type OAuthPollReply = {status: string; accountId?: string | null; error?: string | null; state: DesktopState};

 let {send, busy, language, targetId, onConnected}: {send: Send; busy: boolean; language: string; targetId?: string; onConnected?: (account: Account) => void} = $props();
 const tr = (s: string) => providerText(s, language);

 let label = $state(''), pending = $state(false), error = $state(''), status = $state('');
 let session = $state<OAuthStartReply | null>(null), copied = $state(false);
 let timer: ReturnType<typeof setInterval> | null = null, polling = false, alive = true;
 const disabled = $derived(busy || pending);

 function stopTimer() {
  if (timer) { clearInterval(timer); timer = null; }
 }

 onDestroy(() => {
  alive = false;
  stopTimer();
  if (session) void invoke('antigravity_oauth_cancel', {sessionId: session.sessionId}).catch(() => {});
 });

 async function pollOnce(sessionId: string) {
  if (polling || !alive || session?.sessionId !== sessionId) return;
  polling = true;
  try {
   const reply = await invoke<OAuthPollReply>('antigravity_oauth_poll', {sessionId});
   if (!alive || session?.sessionId !== sessionId) return;
   if (reply.status === 'pending') return;
   stopTimer();
   if (reply.status === 'completed') {
    session = null;
    status = tr('Account connected.');
    await send({method: 'state'});
    const matched = reply.accountId ? reply.state.accounts.find(a => a.id === reply.accountId) : reply.state.accounts.find(a => a.family === 'antigravity');
    if (matched) onConnected?.(matched);
   } else {
    session = null;
    error = tr(reply.error || 'Could not complete sign-in. Try again.');
   }
  } catch {
   // Transient poll hiccup; keep polling while session lives.
  } finally {
   polling = false;
  }
 }

 async function startSignIn() {
  if (disabled) return;
  pending = true; error = ''; status = ''; copied = false;
  stopTimer();
  try {
   const started = await invoke<OAuthStartReply>('antigravity_oauth_start', {label, targetId: targetId ?? null});
   if (!alive) return;
   session = started;
   timer = setInterval(() => void pollOnce(started.sessionId), 1200);
  } catch {
   error = tr('Could not start Google sign-in. Try again.');
  } finally {
   pending = false;
  }
 }

 async function reopenBrowser() {
  if (!session || disabled) return;
  pending = true; error = '';
  try {
   await invoke('antigravity_oauth_reopen', {url: session.url});
  } catch {
   error = tr('Could not open the browser. Copy the sign-in link instead.');
  } finally {
   pending = false;
  }
 }

 async function cancelSignIn() {
  stopTimer();
  const activeId = session?.sessionId;
  session = null; error = ''; status = '';
  if (activeId) await invoke('antigravity_oauth_cancel', {sessionId: activeId}).catch(() => {});
 }
</script>

<section class="account-onboarding" aria-label={tr('Connect Account')}>
 <p class="group-description">{tr(targetId ? 'Sign in to this Google account in your browser to restore quota updates.' : 'Sign in with a Google account in your browser to track it alongside your current login. Your active Antigravity session stays unchanged.')}</p>
 {#if !targetId && !session}<InputField label={tr('Account Note (Optional)')} value={label} maxlength={120} {disabled} oninput={e => { label = e.currentTarget.value; }}/>{/if}
 {#if !session}
  <div class="onboarding-actions">
   <Button size="sm" variant="secondary" {disabled} aria-busy={pending} onclick={() => void startSignIn()}>{tr(targetId ? 'Sign In with Google in Browser' : 'Add Google Account in Browser')}</Button>
  </div>
 {:else}
  <ol class="login-steps">
   <li>
    <span>{tr(session.opened ? 'Choose your Google account in the browser window that opened and grant access.' : 'Your browser did not open automatically. Copy the sign-in link below and open it in your browser.')}</span>
    <div class="onboarding-actions">
     <Button size="sm" variant="ghost" {disabled} onclick={() => void navigator.clipboard.writeText(session!.url).then(() => { copied = true; })}>{#if copied}<Check size={14}/>{tr('Copied')}{:else}{tr('Copy Sign-In Link')}{/if}</Button>
     <Button size="sm" variant="ghost" {disabled} onclick={() => void reopenBrowser()}>{tr('Reopen Browser')}</Button>
     <Button size="sm" variant="ghost" {disabled} onclick={() => void cancelSignIn()}>{tr('Cancel')}</Button>
    </div>
    <small>{tr('Waiting for browser authorization… This page updates automatically once finished.')}</small>
   </li>
  </ol>
 {/if}
 {#if status}<p class="group-description" role="status">{status}</p>{/if}
 {#if error}<p class="inline-error" role="alert">{error}</p>{/if}
</section>
