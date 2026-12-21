/** Presentation values contain no recovery phrase, passkey or account credential. */
export type AccountBackupCommand =
  | {action:'close'|'back'|'setup.validate'|'setup.cancelValidation'|'setup.copy'|'setup.finish'|'restore.prepare'|'restore.confirm'}
  | {action:'setup.begin';passkey:boolean}
  | {action:'setup.consent';saved:boolean;understands:boolean}
  | {action:'restore.mode';mode:'passkey'|'recoveryCode'}
  | {action:'restore.consent';value:boolean};
export type BackupReviewRow={title:string;before:string;after:string;notes?:string[]};
export type BackupReviewSection={id:string;rows:BackupReviewRow[];notes:{text:string;role:'contentChange'|'cacheWarning'}[]};
export type AccountBackupFlowState={
  kind:'backupSetup'|'backupRestore';title:string;busy:boolean;canBack:boolean;canClose:boolean;success:boolean;
  step:'overview'|'validatePasskey'|'recoveryPhrase'|'complete';error:string;copied:boolean;canContinue:boolean;
  supportsPasskey:boolean;selectedPasskey:boolean;saved:boolean;understands:boolean;
  mode:'passkey'|'recoveryCode';modes:{id:'passkey'|'recoveryCode';title:string;unavailable:boolean}[];
  status:{title:string;detail:string;tone:'green'|'warning'|'neutral'}|null;review:BackupReviewSection[]|null;
  resolverConfirmationRequired:boolean;resolverConfirmed:boolean;
};
/** Each platform supplies secure credential atoms and a controller command port. */
export type AccountBackupCommandPort=(command:AccountBackupCommand)=>void|Promise<unknown>;
