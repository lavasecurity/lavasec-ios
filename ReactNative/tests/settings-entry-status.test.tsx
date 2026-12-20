// QA's independent native navigator is qualified by device-qa-presentation-lifecycle.
jest.mock('../review/QAFlowAdapter.ios',()=>{const {View}=require('react-native');return {QAFlowAdapter:({id}:any)=><View testID="qa-flow-adapter" nativeVisitID={id}/>};});
import type {PropsWithChildren} from 'react';
import {View} from 'react-native';
import {act, fireEvent, render, screen} from '@testing-library/react-native';
import type {AppSnapshot} from '../app/contract';
import type {AppStore} from '../app/store';
import {ReviewContext, type ReviewState} from '../review/ReviewContext';
import {SettingsScreen, AccountScreen} from '../review/SettingsScreens';
import {DeviceQAScreen, FeedbackSettingsScreen} from '../review/NativePageScreen';
import {initialSession} from '../review/session';

const mockNavigate = jest.fn();
const mockGoBack = jest.fn();
const mockNavigation = {navigate: mockNavigate, goBack: mockGoBack, setOptions: jest.fn(),addListener:jest.fn(()=>()=>{})};
jest.mock('@react-navigation/native', () => ({useNavigation: () => mockNavigation, useIsFocused: () => true, usePreventRemove: jest.fn(), useScrollToTop: jest.fn()}));
jest.mock('react-native-safe-area-context', () => ({SafeAreaInsetsContext:require('react').createContext(null),useSafeAreaInsets: () => ({top: 59, bottom: 34, left: 0, right: 0})}));
jest.mock('../specs/LavaDecorationNativeComponent', () => ({__esModule: true, default: require('react-native').View}));
jest.mock('../specs/LavaChoiceNativeComponent', () => require('./native-choice-mock'));
jest.mock('../specs/LavaSliderNativeComponent', () => ({__esModule: true, default: require('react-native').View}));
jest.mock('../specs/NativeLavaReview', () => ({__esModule: true, default: {getGuardAccents: () => '{}', close: jest.fn()}}));

const base = {
  qaTools: true, plus: {enabled: false}, account: {signedIn: true},
} as unknown as AppSnapshot;
function Provider({children, live = base, app}: PropsWithChildren<{live?: AppSnapshot; app?: AppStore}>) {
  return <ReviewContext.Provider value={{app, live, session: initialSession(), setSession: jest.fn()} as unknown as ReviewState}>{children}</ReviewContext.Provider>;
}
beforeEach(() => {mockNavigate.mockClear(); mockGoBack.mockClear();});

test('Settings keeps shared destination indicators and includes the native pages', () => {
  render(<Provider><SettingsScreen /></Provider>);
  const rows = screen.getAllByTestId(/^row\.[^.]+$/);
  expect(rows.length).toBeGreaterThanOrEqual(10);
  for (const row of rows) {
    const indicators = row.findAll((node: {type: unknown; props: {symbol?: string}}) => node.type === View && ['chevron.right','arrow.up.right'].includes(node.props.symbol??''));
    expect(indicators).toHaveLength(1);
    expect(indicators[0]!.props.accessible).toBe(false);
    expect(row.props.accessibilityRole).toBe('button');
  }
  expect(screen.getByTestId('row.Device QA')).toBeTruthy();
  expect(screen.getByTestId('row.Feedback')).toBeTruthy();
});

test('Settings Feedback opens its native sheet while Device QA preserves its settings authorization', async () => {
  const command = jest.fn(async () => null);
  render(<Provider app={{command} as unknown as AppStore}><SettingsScreen /></Provider>);
  fireEvent.press(screen.getByTestId('row.Feedback'));
  expect(command).toHaveBeenCalledWith({type:'native.flow',flow:'feedback'});
  expect(mockNavigate).not.toHaveBeenCalledWith('Feedback');
  await act(async () => fireEvent.press(screen.getByTestId('row.Device QA')));
  expect(command).toHaveBeenCalledWith({type: 'navigation.authorize', surface: 'appSettings'});
  expect(mockNavigate).toHaveBeenLastCalledWith('DeviceQA');
  expect(command.mock.calls).toHaveLength(2);
});

test('Device QA delegates to one RN visit while the owning React stack retains Back',()=>{
  const view=render(<Provider app={{command:jest.fn()} as unknown as AppStore}><DeviceQAScreen/></Provider>);
  const id=screen.getByTestId('qa-flow-adapter').props.nativeVisitID;
  expect(id).toMatch(/^device-qa-/);
  view.rerender(<Provider live={undefined} app={{command:jest.fn()} as unknown as AppStore}><DeviceQAScreen/></Provider>);
  expect(screen.getByTestId('qa-flow-adapter').props.nativeVisitID).toBe(id);
  expect(mockGoBack).not.toHaveBeenCalled();
});

test('preview feedback returns through its React sheet and has no native page body',()=>{
  render(<Provider><FeedbackSettingsScreen/></Provider>);
  expect(screen.queryByTestId('feedback-settings-page')).toBeNull();
  expect(screen.getByText('Choose a topic')).toBeTruthy();
  const options=mockNavigation.setOptions.mock.calls.at(-1)![0];
  options.unstable_headerLeftItems()[0].onPress();expect(mockGoBack).toHaveBeenCalledTimes(1);
});

test('file actions are available without account state and have no cloud status',()=>{
  render(<Provider><AccountScreen /></Provider>);
  expect(screen.getByRole('button',{name:'Export Backup'})).toBeEnabled();
  expect(screen.getByRole('button',{name:'Import Backup'})).toBeEnabled();
  expect(screen.queryByRole('switch')).toBeNull();
});
