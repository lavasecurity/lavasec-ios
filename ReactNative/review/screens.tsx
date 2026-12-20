import {useOnboardingDestination} from './onboarding-geometry';
import {usePresentationNativeLayout} from '../app/use-presentation-readiness';
export {DNSPatchScreen} from './DNSPatchScreen';
export {AutoSwitchScreen,FeedbackSettingsScreen,DeviceQAScreen} from './NativePageScreen';
export {VPNChainingScreen} from './VPNChainingScreen';
import {useMascotTapInteraction} from './mascot-interaction';
import type {GuardCommand} from '../app/contract';
import {useIsFocused,useNavigation} from '@react-navigation/native';
import {Alert, localized} from '../app/presentation';
import {useEffect,useRef,useState} from 'react';
import {AppState} from 'react-native';
import {Group} from './scaffold';
import {LavaActionButton} from '../src';
import {LavaComponentGallery} from '../gallery/LavaComponentGallery';
import {Copy, Row, Screen} from './primitives';
import {useReview,useRouteBodyConcealed} from './ReviewContext';
import {activeFilterSummary,todaySummary} from './connection-model';
import {ExploreInvitation,GuardSummaries,ProtectionHero,StoryColumns,StoryStack,StorySurface} from './story-scaffold';
import {previewNotice, useReviewNavigation} from './navigation';
export type {ReviewRoutes} from './navigation';
export {previewNotice} from './navigation';
export * from './SettingsScreens';
export * from './FilterScreens';
export * from './DiagnosticScreens';
export {FeedbackScreen} from './FeedbackScreen';
export {ActivityScreen} from './ActivityScreen';
export {SudokuScreen} from './SudokuScreen';
export {ExploreScreen} from './ExploreScreen';
export {DomainCheckScreen} from './DomainCheckScreen';

export function GuardScreen() {
  const nav=useReviewNavigation();const {session,look,app,live,onboardingPreview}=useReview();
  const concealed=useRouteBodyConcealed();
  const shared=useOnboardingDestination();
  const ready=shared.setup?.page===5&&['arriving','ready'].includes(shared.setup.phase);
  const rawNav=useNavigation();const revealing=useRef(false);const active=useRef(true);const revealEpoch=useRef(0);
  const taps=useRef({count:0,last:0});const focused=useIsFocused();
  const [foreground,setForeground]=useState(AppState.currentState==='active');
  const mascotInteraction=useMascotTapInteraction(true,live?.protection.mood==='awake');
  const gesture=(value:'start'|'end'|'tap'|'reveal')=>{if(onboardingPreview)return;void app?.command({type:'guard.gesture',gesture:value}).catch(()=>{});};
  useEffect(()=>{
    const reset=()=>{taps.current.count=0;gesture('end');};
    active.current=focused;if(!focused)reset();
    const listener=AppState.addEventListener('change',state=>{setForeground(state==='active');if(state!=='active')reset();if(state==='background')++revealEpoch.current;});
    return()=>{active.current=false;++revealEpoch.current;listener.remove();reset();};
  },[focused,app]);
  const reveal=()=>{
    taps.current.count=0;gesture('end');
    if(!app){nav.navigate('Guardian');return;}if(revealing.current)return;revealing.current=true;const started=revealEpoch.current;
    void app.command({type:'navigation.authorize',surface:'appSettings'}).then(()=>{if(active.current&&started===revealEpoch.current){gesture('reveal');rawNav.navigate('Guardian' as never);}}).catch(error=>{if(active.current&&error.message!=='Authentication cancelled.')Alert.alert('Lava',error.message);}).finally(()=>{revealing.current=false;});
  };
  const mascotTap=()=>{
    mascotInteraction.tap();
    const now=Date.now();
    taps.current={count:now-taps.current.last>=1200?1:taps.current.count+1,last:now};
    if(taps.current.count===5){taps.current.count=0;nav.navigate('Sudoku');}
  };
  const protection=onboardingPreview?undefined:live?.protection;
  const command=async (input:GuardCommand)=>{
    if(onboardingPreview||shared.setup)return;
    if(!app)return previewNotice();
    await app.command(input).catch(error=>{
      if(input.type==='protection.pause'&&error.message==='Authentication cancelled.')return;
      Alert.alert('Lava',error.message);
    });
  };
  const mood=mascotInteraction.grateful&&protection?.mood==='awake'?'grateful':protection?.mood??'sleeping';
  return <Screen wide><StoryColumns primary={<ProtectionHero ready={ready} protection={protection} onCommand={command}
    active={focused&&foreground&&!concealed} look={look} mood={mood} gesturesEnabled={focused&&foreground}
    onGesture={value=>{if(value==='end')gesture('end');else if(focused&&foreground){if(value==='reveal')reveal();else if(value==='tap')mascotTap();else gesture('start');}}}
    accessibilityActions={[{name:'playSudoku',label:localized('Play Sudoku')},{name:'changeGuardian',label:localized('Change Lava Guard')}]}
    onAccessibilityAction={event=>{if(event.nativeEvent.actionName==='playSudoku')nav.navigate('Sudoku');else if(event.nativeEvent.actionName==='changeGuardian')reveal();}}
  />} secondary={<StoryStack>
    <GuardSummaries today={todaySummary(live,session)} filter={activeFilterSummary(live,session)} onActivity={()=>nav.navigate('Activity')} onFilters={()=>nav.navigate('Filters')}/>
    <Group testID="guard.tools">
      {(!app||live?.domainCheckAvailable)&&<Row intent="page" testID="guard.check-domain" title="Check a domain" icon="magnifyingglass" onPress={()=>nav.navigate('DomainCheck')}/>}
      <ExploreInvitation attention={live?.discoveries?.['ios27Patch.settings']===true} onPress={()=>nav.navigate('Explore')}/>
    </Group>
  </StoryStack>}/></Screen>;
}
export function ComponentsScreen() {const onLayout=usePresentationNativeLayout();return <LavaComponentGallery onLayout={onLayout}/>;}

export function RuntimeError({message, retry}: {message: string; retry: () => void}) {
  return <StorySurface><Copy role="body">{message}</Copy><LavaActionButton title="Try again" onPress={retry}/></StorySurface>;
}

export {CustomEntryScreen} from './NativePageScreen';
