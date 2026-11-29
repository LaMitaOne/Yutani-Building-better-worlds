unit Yutani.Audio.PiperTTS;

{==============================================================================*
 *  Yutani.Audio.PiperTTS - Offline TTS (Piper/VITS via sherpa-onnx)
 *                           with automatic Windows SAPI fallback
 *------------------------------------------------------------------------------
 *  Version: 1.0
 *  Author : Lara Miriam Tamy Reschke / LamitaOne
 *
 *  Self-contained text-to-speech component for the Yutani avatar project.
 *
 *  Primary engine: local Piper VITS ONNX voices rendered through the
 *  ultralight FreePascal bridge DLL 'sherpa_tts_bridge.dll' (compiled
 *  from the original FPC unit sherpa_onnx.pas), which lives in the
 *  'sherpa\' subfolder next to sherpa-onnx-c-api.dll and onnxruntime.dll.
 *  This unit talks to the bridge through five flat C functions - no
 *  sherpa_onnx.pas needed on the Delphi side. All bridge imports are
 *  declared 'delayed', so the EXE starts even when the DLL is missing;
 *  EnsureModuleLoaded registers the 'sherpa\' subfolder (SetDllDirectoryW)
 *  and probes availability BEFORE the first call. If the bridge, the
 *  sherpa runtime DLLs or the .onnx model files are missing, the unit
 *  automatically falls back to the Windows SAPI voice (ISpVoice via raw
 *  COM calls against ole32.dll - no ComObj/VCL needed), so the avatar
 *  always makes sound.
 *
 *  Playback path (sherpa/Piper mode):
 *    - Speak() enqueues text; a worker thread calls
 *      SherpaBridge_Generate() and appends the float32 samples to a
 *      locked playback buffer.
 *    - A custom ma_data_source (see TYutaniTtsDataSource) feeds one permanent
 *      ma_sound created through MiniAudio4Delphi. The MiniAudio mixing thread
 *      pulls samples from the queue, which never blocks the UI/render loop.
 *    - The playback callback (VtRead) continuously computes a smoothed RMS
 *      amplitude (CurrentAmplitude, 0.0..1.0, attack/release envelope) which
 *      can be read from the 3D render loop every frame to drive the avatar's
 *      mouth animation.
 *
 *  Playback path (SAPI fallback):
 *    - The worker thread speaks through ISpVoice::Speak(SPF_ASYNC) and polls
 *      WaitUntilDone; the OS renders the audio. Since SAPI does not expose
 *      the samples to us, the mouth envelope is approximated from the
 *      speaking state (documented approximation, still good enough for lip
 *      sync).
 *
 *  Style / conventions follow MiniAudio4Delphi.pas:
 *  - opaque Pointer handles for C objects, cdecl function pointer types
 *  - dynamic loading, no static external dependencies
 *  - runtime units used: System.SysUtils, System.Classes, System.JSON,
 *    Winapi.Windows (ole32 functions are declared as external WinAPI imports,
 *    just like Winapi.Windows does for kernel32 - no COM framework units).
 *
 *  Target: Win64, Delphi 12 / 13.
 *  IMPORTANT threading rules:
 *  - Create / SetupPiperVoice / AttachEngine / Destroy must be called from
 *    the thread that owns the ma_engine (usually the main thread), in this
 *    order: Create -> SetupPiperVoice -> AttachEngine.
 *  - Speak / StopSpeaking / IsSpeaking / CurrentAmplitude may be called from
 *    any thread.
 *  - OnSpeakStart / OnSpeakEnd / OnError / OnFallback are fired from the
 *    worker thread; marshal to the UI thread yourself (see demo).
 *==============================================================================}

{$POINTERMATH ON}   // enables Dst + Done / ABuffer[I] style pointer arithmetic

interface

uses
  System.SysUtils, System.Classes, Winapi.Windows, MiniAudio4Delphi;

const
  { Ultralight FreePascal bridge DLL (compiled from the original FPC
    sherpa_onnx.pas); lives in the 'sherpa\' subfolder next to
    sherpa-onnx-c-api.dll and onnxruntime.dll. }
  SHERPA_BRIDGE_DLL = 'sherpa_tts_bridge.dll';

  { Dependencies of the bridge - only used for the setup diagnosis. }
  SHERPA_LIB = 'sherpa-onnx-c-api.dll';

  // ---- miniaudio constants (see miniaudio.h) ----
  MA_FORMAT_F32 = 5;    // ma_format_f32
  MA_FORMAT_S16 = 2;    // ma_format_s16
  MA_SUCCESS = 0;
  MA_INVALID_OPERATION = -3;
  MA_AT_END = -17;
  MA_BUSY = -19;
  MA_NOT_IMPLEMENTED = -29;
  MA_DEVICE_TYPE_CAPTURE = 2;    // ma_device_type_capture

  // ---- SAPI constants (see sapi.idl) ----
  SPF_ASYNC = $0001;
  SPF_PURGEBEFORESPEAK = $0002;
  SPRS_IS_SPEAKING = $0002;  // SPVOICESTATUS.dwRunningState bit

  // Win64 size of ma_data_source_vtable / ma_data_source_base (miniaudio.h)
  MA_DATA_SOURCE_VTABLE_SIZE = 56;
  MA_DATA_SOURCE_BASE_SIZE = 72;

  // Default Piper voice parameters (sherpa-onnx piper examples)
  PIPER_DEFAULT_NOISE_SCALE = 0.667;
  PIPER_DEFAULT_NOISE_SCALE_W = 0.8;
  PIPER_DEFAULT_LENGTH_SCALE = 1.0;
  PIPER_DEFAULT_NUM_THREADS = 1;
  PIPER_DEFAULT_MAX_SENTENCES = 1;
  PIPER_DEFAULT_SILENCE_SCALE = 0.2;

{##############################################################################}
{# FPC bridge DLL imports (flat C API, cdecl, Win64)                          #}
{#                                                                            #}
{# Ultralight FreePascal bridge 'sherpa_tts_bridge.dll', compiled from the    #}
{# original FPC unit sherpa_onnx.pas. The bridge owns all sherpa-onnx C       #}
{# records and the TTS object internally - this unit needs NO sherpa_onnx.pas #}
{# on the Delphi side. All imports are 'delayed': the EXE starts even when    #}
{# the bridge is not installed; the error surfaces at the first call and is   #}
{# caught by the SAPI fallback.                                               #}
{#                                                                            #}
{# Contract: Init returns the model sample rate (> 0) on success; Generate    #}
{# returns <> 0 on success and hands out DLL-owned sample memory which the    #}
{# caller MUST release with SherpaBridge_FreeSamples.                         #}
{##############################################################################}

function SherpaBridge_Version: PAnsiChar; cdecl; external SHERPA_BRIDGE_DLL delayed;
function SherpaBridge_Init(ModelPath, TokensPath, DataDir, LexiconPath, DictDir: PAnsiChar;
  NoiseScale, NoiseScaleW, LengthScale, SilenceScale: Single;
  NumThreads, MaxNumSentences, Debug: Integer): Integer; cdecl; external SHERPA_BRIDGE_DLL delayed;
function SherpaBridge_Generate(Text: PAnsiChar; SpeakerId: Integer; Speed: Single;
  out OutSamples: PSingle; out OutNumSamples: Integer; out OutSampleRate: Integer): Integer; cdecl; external SHERPA_BRIDGE_DLL delayed;
procedure SherpaBridge_FreeSamples(Samples: PSingle); cdecl; external SHERPA_BRIDGE_DLL delayed;
procedure SherpaBridge_Shutdown; cdecl; external SHERPA_BRIDGE_DLL delayed;

type
  // ============================================================================
  // miniaudio custom data source bindings (Win64 layout of
  // ma_data_source_vtable / ma_data_source_base, see miniaudio.h)
  // ============================================================================

  TMaDataSourceReadProc = function(pDataSource: Pointer; pFramesOut: Pointer; frameCount: UInt64; pFramesRead: PUInt64): Integer; cdecl;

  TMaDataSourceSeekProc = function(pDataSource: Pointer; frameIndex: UInt64): Integer; cdecl;

  TMaDataSourceGetDataFormatProc = function(pDataSource: Pointer; pFormat: PCardinal; pChannels: PCardinal; pSampleRate: PCardinal; pChannelMap: Pointer; channelMapCap: NativeUInt): Integer; cdecl;

  TMaDataSourceGetCursorProc = function(pDataSource: Pointer; pCursor: PUInt64): Integer; cdecl;

  TMaDataSourceGetLengthProc = function(pDataSource: Pointer; pLength: PUInt64): Integer; cdecl;

  TMaDataSourceSetLoopingProc = function(pDataSource: Pointer; isLooping: Integer): Integer; cdecl;

  TMaDataSourceVtable = record
    onRead: TMaDataSourceReadProc;
    onSeek: TMaDataSourceSeekProc;
    onGetDataFormat: TMaDataSourceGetDataFormatProc;
    onGetCursor: TMaDataSourceGetCursorProc;
    onGetLength: TMaDataSourceGetLengthProc;
    onSetLooping: TMaDataSourceSetLoopingProc;
    flags: Cardinal;
  end;

  TMaDataSourceBase = record
    vtable: Pointer;
    rangeBegInFrames: UInt64;
    rangeEndInFrames: UInt64;      // $FFFFFFFFFFFFFFFF = unranged (default)
    loopBegInFrames: UInt64;
    loopEndInFrames: UInt64;
    pCurrent: Pointer;
    pNext: Pointer;
    onGetNext: Pointer;
    isLooping: Integer;            // MA_ATOMIC(4, ma_bool32)
    Reserved: Integer;             // tail padding so the record is 72 bytes
  end;

  // The data source object we hand to ma_sound_init_from_data_source.
  // Base MUST be the first field; Owner is our private app data.
  PYutaniTtsDataSource = ^TYutaniTtsDataSource;

  TYutaniTtsDataSource = record
    Base: TMaDataSourceBase;
    Owner: Pointer;                // TYutaniPiperTTS instance
  end;

  // ============================================================================
  // Events / class
  // ============================================================================

  TPiperNotifyEvent = procedure(Sender: TObject) of object;

  TPiperTextEvent = procedure(Sender: TObject; const AText: string) of object;

  TPiperMessageEvent = procedure(Sender: TObject; const AMsg: string) of object;

  TTtsEngineKind = (tekUninitialized, tekSherpaPiper, tekSapi);

  { TYutaniPiperTTS - text-to-speech with MiniAudio playback and SAPI fallback.
    Usage: Create -> SetupPiperVoice (falls back to SAPI automatically) ->
    AttachEngine (from the engine-owning thread) -> Speak(...) from anywhere. }
  TYutaniPiperTTS = class(TObject)
  private
    // ---- class-level sherpa DLL management (shared by all instances) ----
    class var
      FModule: THandle;
    class var
      FModuleLoaded: Boolean;
    class var
      FModuleStatus: string;
    { Version reported by the loaded bridge DLL (SherpaBridge_Version) or
      'unknown (...)' when the call fails - diagnostics only. }
    class var
      FLibraryVersion: string;
    class var
      FModuleLock: TRTLCriticalSection;

    class constructor ClassCreate;
    class destructor ClassDestroy;
    class procedure EnsureModuleLoaded; static;
  private
    { No FTts object here: the TTS handle lives INSIDE the FPC bridge DLL
      (created by SherpaBridge_Init, released by SherpaBridge_Shutdown). }
    FEngineKind: TTtsEngineKind;
    FEngine: ma_engine;               // MiniAudio engine (not owned)
    FSound: ma_sound;                 // permanent voice sound (allocated)
    FDataSource: TYutaniTtsDataSource;
    FDataSourceSampleRate: Integer;   // rate reported to miniaudio

    // ---- worker thread state ----
    FWorker: TThread;                 // TYutaniTtsWorkerThread (impl section)
    FWakeup: THandle;                 // manual-reset event
    FShutdown: Boolean;               // set in Destroy (main thread)
    FCancelSpeak: Boolean;            // set by StopSpeaking
    FCancelEpoch: Integer;            // incremented by StopSpeaking (atomic-ish)
    FQueueLock: TRTLCriticalSection;
    FQueue: TStringList;              // pending utterances

    // ---- playback buffer (worker writes, mixer reads) ----
    FPlayLock: TRTLCriticalSection;
    FSamples: TArray<Single>;         // float32 mono sample ring storage
    FTotalAppended: UInt64;           // frames appended by the worker
    FTotalRead: UInt64;               // frames delivered to miniaudio so far
    // ring positions are derived: pos = counter mod Length(FSamples)

    // ---- mouth amplitude (mixer/worker write, render loop reads) ----
    FAmplitude: Single;               // 4-byte aligned; atomic on x64
    FSpeaking: Boolean;               // worker: between Start/End events

    // ---- piper voice configuration ----
    FModelPath: string;
    FLexiconPath: string;
    FTokensPath: string;
    FEspeakDataDir: string;
    FDictDir: string;
    FRuleFsts: string;
    FNoiseScale: Single;
    FNoiseScaleW: Single;
    FLengthScale: Single;
    FNumThreads: Integer;
    FDebug: Integer;
    FProvider: string;
    FMaxNumSentences: Integer;
    FSilenceScale: Single;
    FSpeakerId: Integer;
    FSpeed: Single;
    FSapiRate: Integer;               // SAPI rate adjustment (-10..10)
    FSapiVolume: Word;                // SAPI volume (0..100)

    FOnSpeakStart: TPiperTextEvent;
    FOnSpeakEnd: TPiperTextEvent;
    FOnFallback: TPiperMessageEvent;
    FOnError: TPiperMessageEvent;

    function GetIsSpeaking: Boolean;
    function GetSampleRate: Integer;
    procedure SetModelPath(const Value: string);
  protected
    // called by the worker thread (implementation section)
    procedure WorkerFireStart(const AText: string);
    procedure WorkerFireEnd(const AText: string);
    procedure WorkerAppendSamples(const ASamples: PSingle; ACount: Integer; ASampleRate: Integer);
    procedure WorkerClearBuffer;
    function WorkerDrained: Boolean;
    procedure WorkerSetSpeaking(AValue: Boolean);
    procedure UpdateAmplitude(const ABuffer: PSingle; AFrames: Integer);
    procedure DoError(const AMsg: string);
    procedure DoFallback(const AReason: string);
    property Shutdown: Boolean read FShutdown;
    property Wakeup: THandle read FWakeup;
    property QueueLock: TRTLCriticalSection read FQueueLock;
    property Queue: TStringList read FQueue;
    property Speaking: Boolean read FSpeaking write FSpeaking;
    property Amplitude: Single read FAmplitude write FAmplitude;
  public
    constructor Create;
    destructor Destroy; override;

    { PUBLIC so the pipeline (Yutani.Audio.Pipeline.pas) can report the
      real engine state right after SetupPiperVoice: tekSherpaPiper means the
      local piper voice is REALLY rendering, tekSapi means the Windows
      fallback took over. }
    property EngineKind: TTtsEngineKind read FEngineKind;

    { PUBLIC read access for the pipeline's WASAPI playback diagnosis: the
      pipeline logs ma_sound_is_playing(Sound) right after AttachEngine and
      probes a %TEMP% WAV through the engine when the sound did not come up
      (nil after a failed ma_sound_init_from_data_source). nil in SAPI mode. }
    property Sound: ma_sound read FSound;

    { Tries to set up the local Piper/VITS voice through sherpa-onnx.
      AModelPath:  the .onnx file (required)
      ATokensPath: tokens.txt (required)
      AEspeakDataDir: espeak-ng-data directory (required unless ALexiconPath set)
      ALexiconPath / ADictDir: optional.
      Returns True when the sherpa engine is active. If the DLL or the model
      files are missing (or creation fails), the instance switches to the
      SAPI fallback, fires OnFallback and returns False - Speak() works
      immediately either way. }
    function SetupPiperVoice(const AModelPath, ATokensPath, AEspeakDataDir: string; const ALexiconPath: string = ''; const ADictDir: string = ''): Boolean;

    { Connects the MiniAudio engine and starts the permanent voice sound.
      Call from the thread that owns the engine, AFTER SetupPiperVoice.
      If no piper voice is available the call is still safe (SAPI mode does
      not need the engine). }
    procedure AttachEngine(AEngine: ma_engine);

    { Asynchronous TTS: returns immediately; the worker thread generates and
      plays the utterance. Thread-safe. }
    procedure Speak(const AText: string);

    { Drops everything queued and currently playing. Thread-safe. }
    procedure StopSpeaking;

    { True while text is queued/generating/playing. Thread-safe. }
    property IsSpeaking: Boolean read GetIsSpeaking;

    { Smoothed RMS mouth amplitude 0.0..1.0 - read this every render frame
      to drive the 3D avatar's jaw/morph targets. Thread-safe (aligned
      Single read). }
    property CurrentAmplitude: Single read FAmplitude;

    { Sample rate of the active voice (piper output rate, or 22050 default
      in SAPI mode). Set before AttachEngine - it configures the data source. }
    property SampleRate: Integer read GetSampleRate;

    // ---- piper/sherpa voice parameters (set BEFORE SetupPiperVoice) ----
    property ModelPath: string read FModelPath write SetModelPath;
    property LexiconPath: string read FLexiconPath write FLexiconPath;
    property TokensPath: string read FTokensPath write FTokensPath;
    property EspeakDataDir: string read FEspeakDataDir write FEspeakDataDir;
    property DictDir: string read FDictDir write FDictDir;
    property RuleFsts: string read FRuleFsts write FRuleFsts;
    property NoiseScale: Single read FNoiseScale write FNoiseScale;
    property NoiseScaleW: Single read FNoiseScaleW write FNoiseScaleW;
    property LengthScale: Single read FLengthScale write FLengthScale;
    property NumThreads: Integer read FNumThreads write FNumThreads;
    property Debug: Integer read FDebug write FDebug;
    property Provider: string read FProvider write FProvider;
    property MaxNumSentences: Integer read FMaxNumSentences write FMaxNumSentences;
    property SilenceScale: Single read FSilenceScale write FSilenceScale;
    property SpeakerId: Integer read FSpeakerId write FSpeakerId;
    property Speed: Single read FSpeed write FSpeed;
    property SapiRate: Integer read FSapiRate write FSapiRate;
    property SapiVolume: Word read FSapiVolume write FSapiVolume;

    { Events - fired from the WORKER thread (marshal to UI yourself).
      OnSpeakStart/OnSpeakEnd bracket one utteration INCLUDING playback. }
    property OnSpeakStart: TPiperTextEvent read FOnSpeakStart write FOnSpeakStart;
    property OnSpeakEnd: TPiperTextEvent read FOnSpeakEnd write FOnSpeakEnd;
    property OnFallback: TPiperMessageEvent read FOnFallback write FOnFallback;
    property OnError: TPiperMessageEvent read FOnError write FOnError;
  end;

{ True if the FPC bridge DLL 'sherpa_tts_bridge.dll' is loadable (from the
  EXE folder or the 'sherpa\' subfolder). }
function SherpaTtsLibraryAvailable: Boolean;

{ Human readable reason when SherpaTtsLibraryAvailable is False ('' if fine). }
function SherpaTtsLibraryStatus: string;

{ Version string the loaded bridge DLL reports via SherpaBridge_Version
  (or 'unknown ...' when no bridge DLL is loaded / the call fails). }
function SherpaTtsLibraryVersion: string;

implementation

uses
  System.Math;

{##############################################################################}
{# SAPI raw COM bindings (no ComObj / SpeechLib dependency)                    #}
{##############################################################################}

const
  COINIT_APARTMENTTHREADED = $2;
  CLSCTX_INPROC_SERVER = $1;
  // IID / CLSID from sapi.idl
  IID_ISpVoice: TGUID = '{6C44DF74-72B9-4992-A1EC-EF996E0422D4}';
  CLSID_SpVoice: TGUID = '{96749377-3391-11D2-9EE3-00C04F797396}';

type
  // ---- SAPI procedure types (COM / stdcall). First parameter is the
  // interface pointer (thiscall-like 'this'), named pThis because 'Self'
  // is reserved in Delphi method scope.
  TSapiSpeakProc = function(pThis: Pointer; pwcs: PWideChar; flags: Cardinal; number: PCardinal): HResult; stdcall;

  TSapiGetStatusProc = function(pThis: Pointer; status: Pointer; bookmark: PPWideChar): HResult; stdcall;

  TSapiSetRateProc = function(pThis: Pointer; adjust: Integer): HResult; stdcall;

  TSapiSetVolumeProc = function(pThis: Pointer; volume: Word): HResult; stdcall;

  TSapiWaitProc = function(pThis: Pointer; msTimeout: Cardinal): HResult; stdcall;

  TSapiReleaseProc = function(pThis: Pointer): Integer; stdcall;

  // SPVOICESTATUS (sapi.idl, natural alignment on Win64 -> 64 bytes)
  TSpVoiceStatus = record
    ulCurrentStream: Cardinal;
    ulLastStreamQueued: Cardinal;
    hrLastResult: HResult;
    dwRunningState: Cardinal;   // 0=busy, SPRS_DONE=1, SPRS_IS_SPEAKING=2
    ulInputWordPos: Cardinal;
    ulInputWordLen: Cardinal;
    ulInputSentPos: Cardinal;
    ulInputSentLen: Cardinal;
    lBookmarkId: Integer;
    PhonemeId: Pointer;         // SPPHONEID (WCHAR*), aligned to 8
    VisemeId: Integer;
    dwReserved1: Cardinal;
    dwReserved2: Cardinal;
  end;

  // vtable slots up to WaitUntilDone (index 32) - layout verified against
  // sapi.idl: IUnknown(0-2), ISpNotifySource(3-9), ISpEventSource(10-12),
  // ISpVoice: SetOutput(13) .. WaitUntilDone(32).
  TSapiVoiceVtable = record
    QueryInterface: Pointer;
    AddRef: Pointer;
    Release: TSapiReleaseProc;
    SetNotifySink: Pointer;
    SetNotifyWindowMessage: Pointer;
    SetNotifyCallbackFunction: Pointer;
    SetNotifyCallbackInterface: Pointer;
    SetNotifyWin32Event: Pointer;
    WaitForNotifyEvent: Pointer;
    GetNotifyEventHandle: Pointer;
    SetInterest: Pointer;
    GetEvents: Pointer;
    GetInfo: Pointer;
    SetOutput: Pointer;
    GetOutputObjectToken: Pointer;
    GetOutputStream: Pointer;
    Pause: Pointer;
    Resume: Pointer;
    SetVoice: Pointer;
    GetVoice: Pointer;
    Speak: TSapiSpeakProc;
    SpeakStream: Pointer;
    GetStatus: TSapiGetStatusProc;
    Skip: Pointer;
    SetPriority: Pointer;
    GetPriority: Pointer;
    SetAlertBoundary: Pointer;
    GetAlertBoundary: Pointer;
    SetRate: TSapiSetRateProc;
    GetRate: Pointer;
    SetVolume: TSapiSetVolumeProc;
    GetVolume: Pointer;
    WaitUntilDone: TSapiWaitProc;
  end;

  PSapiVoiceVtable = ^TSapiVoiceVtable;

  PSapiVoice = ^TSapiVoice;

  TSapiVoice = record
    lpVtbl: PSapiVoiceVtable;
  end;

{ ole32 / kernel32 imports for raw COM. Declared here (not via Winapi.Windows)
  so the unit also compiles with older Delphi versions that lack them. }
function CoInitializeEx(pvReserved: Pointer; coInit: Cardinal): HResult; stdcall; external 'ole32.dll' name 'CoInitializeEx';

procedure CoUninitialize; stdcall; external 'ole32.dll' name 'CoUninitialize';

function CoCreateInstance(clsid: PGUID; unkOuter: Pointer; dwClsContext: Cardinal; iid: PGUID; out pv): HResult; stdcall; external 'ole32.dll' name 'CoCreateInstance';

{##############################################################################}
{# Worker thread                                                              #}
{##############################################################################}

type
  TYutaniTtsWorkerThread = class(TThread)
  private
    FOwner: TYutaniPiperTTS;
    FSapiVoice: PSapiVoice;             // COM voice (created lazily, worker STA)
    FSapiComReady: Boolean;
    function EnsureSapiVoice: PSapiVoice;
    procedure SpeakViaSapi(const AText: string);
    procedure SpeakViaSherpa(const AText: string);
  protected
    procedure Execute; override;
  public
    constructor Create(AOwner: TYutaniPiperTTS);
    destructor Destroy; override;
  end;

constructor TYutaniTtsWorkerThread.Create(AOwner: TYutaniPiperTTS);
begin
  FOwner := AOwner;
  FSapiComReady := False;
  FSapiVoice := nil;
  inherited Create(False); // start immediately
end;

destructor TYutaniTtsWorkerThread.Destroy;
begin
  if FSapiVoice <> nil then
  begin
    FSapiVoice^.lpVtbl^.Release(FSapiVoice);
    FSapiVoice := nil;
  end;
  if FSapiComReady then
  begin
    CoUninitialize;
    FSapiComReady := False;
  end;
  inherited;
end;

function TYutaniTtsWorkerThread.EnsureSapiVoice: PSapiVoice;
var
  HR: HResult;
  Unk: PSapiVoice;
begin
  Result := FSapiVoice;
  if Result <> nil then
    Exit;

  if not FSapiComReady then
  begin
    // SAPI objects are apartment aware; a worker thread needs its own init.
    HR := CoInitializeEx(nil, COINIT_APARTMENTTHREADED);
    if Failed(HR) and (HR <> HResult($80010106)) then // RPC_E_CHANGED_MODE: use the existing init
      raise Exception.CreateFmt('CoInitializeEx failed: 0x%.8x', [Cardinal(HR)]);
    FSapiComReady := True;
  end;

  Unk := nil;
  HR := CoCreateInstance(@CLSID_SpVoice, nil, CLSCTX_INPROC_SERVER, @IID_ISpVoice, Unk);
  if Failed(HR) or (Unk = nil) then
    raise Exception.CreateFmt('CoCreateInstance(SpVoice) failed: 0x%.8x', [Cardinal(HR)]);

  Unk^.lpVtbl^.SetRate(Unk, FOwner.FSapiRate);
  Unk^.lpVtbl^.SetVolume(Unk, FOwner.FSapiVolume);

  FSapiVoice := Unk;
  Result := Unk;
end;

procedure TYutaniTtsWorkerThread.SpeakViaSapi(const AText: string);
{ SAPI renders the audio itself; we do not see the samples, so the mouth
  amplitude is approximated by modulating a smoothed envelope while
  dwRunningState reports SPRS_IS_SPEAKING (documented approximation). }
var
  Voice: PSapiVoice;
  HR: HResult;
  Status: TSpVoiceStatus;
  T0, T1: Cardinal;
  Phase: Single;
  StartEpoch, CurEpoch: Integer;
begin
  Voice := EnsureSapiVoice;

  HR := Voice^.lpVtbl^.Speak(Voice, PWideChar(AText), SPF_ASYNC or SPF_PURGEBEFORESPEAK, nil);
  if Failed(HR) then
    raise Exception.CreateFmt('ISpVoice::Speak failed: 0x%.8x', [Cardinal(HR)]);

  StartEpoch := FOwner.FCancelEpoch;

  // Poll until SAPI reports done / the utterance is cancelled / shutdown.
  T0 := GetTickCount;
  repeat
    HR := Voice^.lpVtbl^.WaitUntilDone(Voice, 30);
    FillChar(Status, SizeOf(Status), 0);
    Voice^.lpVtbl^.GetStatus(Voice, @Status, nil);

    CurEpoch := FOwner.FCancelEpoch;
    if (CurEpoch <> StartEpoch) or FOwner.FShutdown then
    begin
      Voice^.lpVtbl^.Speak(Voice, nil, SPF_PURGEBEFORESPEAK, nil);
      Break;
    end;

    if (Status.dwRunningState and SPRS_IS_SPEAKING) <> 0 then
    begin
      // ~3.3 Hz jaw movement, smoothed
      T1 := GetTickCount - T0;
      Phase := Sin(T1 * 0.0207);
      FOwner.Amplitude := 0.45 + 0.35 * Phase;
    end
    else
      FOwner.Amplitude := 0.0;
  until (HR = S_OK) or ((Status.dwRunningState and SPRS_IS_SPEAKING) = 0);

  FOwner.Amplitude := 0.0;
end;

procedure TYutaniTtsWorkerThread.SpeakViaSherpa(const AText: string);
var
  Utf8: AnsiString;
  Cleaned: string;
  StartEpoch, CurEpoch: Integer;
  OldDir, VoiceDir: string;
  SamplesPtr: PSingle;
  NumSamples, OutRate, GenResult: Integer;
  GenerateFailed: Boolean;
  RaiseGeneratedFailure: Boolean;
begin
  { Typographic characters are poison for espeak-ng inside sherpa-onnx:
    en dash, em dash, German low/high quotes, curly apostrophe and ellipsis
    frequently make the tokenizer bail out and the generate call fail.
    Normalize to plain ASCII BEFORE the text reaches the C API. }
  Cleaned := AText;
  Cleaned := StringReplace(Cleaned, #$2013, '-', [rfReplaceAll]);  // EN DASH
  Cleaned := StringReplace(Cleaned, #$2014, '-', [rfReplaceAll]);  // EM DASH
  Cleaned := StringReplace(Cleaned, #$201E, '"', [rfReplaceAll]); // DOUBLE LOW-9 QUOTE
  Cleaned := StringReplace(Cleaned, #$201C, '"', [rfReplaceAll]); // LEFT DOUBLE QUOTE
  Cleaned := StringReplace(Cleaned, #$201D, '"', [rfReplaceAll]); // RIGHT DOUBLE QUOTE
  Cleaned := StringReplace(Cleaned, #$2019, #$27, [rfReplaceAll]); // RIGHT SINGLE QUOTE
  Cleaned := StringReplace(Cleaned, #$2026, '...', [rfReplaceAll]); // HORIZONTAL ELLIPSIS

  Utf8 := AnsiString(UTF8Encode(Cleaned));
  OldDir := GetCurrentDir;
  VoiceDir := ExtractFileDir(FOwner.FModelPath);
  if DirectoryExists(VoiceDir) then
    SetCurrentDir(VoiceDir);
  SamplesPtr := nil;
  NumSamples := 0;
  OutRate := 0;
  GenerateFailed := False;
  RaiseGeneratedFailure := False;
  try
    { Bridge call: returns <> 0 on success and hands out DLL-owned float32
      samples (freed below via SherpaBridge_FreeSamples). SpeakerId/Speed
      map to the FSpeakerId / FSpeed properties; the silence scale was
      already fixed at Init time. Any exception (DLL trouble, ORT loader
      hiccup) is caught and routed to SAPI - the avatar must stay audible. }
    try
      GenResult := SherpaBridge_Generate(PAnsiChar(Utf8), FOwner.FSpeakerId,
        FOwner.FSpeed, SamplesPtr, NumSamples, OutRate);
    except
      on E: Exception do
      begin
        FOwner.DoFallback('sherpa bridge generate raised (' + E.Message + ') - falling back to Windows SAPI');
        GenerateFailed := True;
        RaiseGeneratedFailure := True; // route to SAPI below (avatar must stay audible)
      end;
    end;

    if (not GenerateFailed) and ((GenResult = 0) or (SamplesPtr = nil) or (NumSamples <= 0)) then
    begin
      // explicit bridge failure - report, no crash, no sound from this path
      FOwner.DoError(Format('SherpaBridge_Generate failed (result %d, %d samples).', [GenResult, NumSamples]));
      GenerateFailed := True; // skip the sample path, keep the drain loop
    end;

    if (not GenerateFailed) and (SamplesPtr <> nil) and (NumSamples > 0) then
      FOwner.WorkerAppendSamples(SamplesPtr, NumSamples, OutRate);
  finally
    // ALWAYS release the DLL-owned sample buffer, success or failure
    if SamplesPtr <> nil then
    begin
      try
        SherpaBridge_FreeSamples(SamplesPtr);
      except
        // bridge DLL vanished - nothing we can free then
      end;
    end;
    SetCurrentDir(OldDir);
  end;

  if GenerateFailed then
  begin
    { An EXCEPTION from the bridge call means the sherpa path is broken
      (DLL vanished, ORT crash) - hand the utterance to Windows SAPI so
      the avatar stays audible. A mere error RESULT (reported via DoError
      above) keeps the old semantics: no sound from this path, but the
      engine stays alive for the next utterance. }
    if RaiseGeneratedFailure then
    begin
      SpeakViaSapi(Cleaned);
      Exit;
    end;
    Exit;
  end;

  StartEpoch := FOwner.FCancelEpoch;

  // Wait until the mixer has drained the playback buffer.
  while (not FOwner.FShutdown) do
  begin
    CurEpoch := FOwner.FCancelEpoch;
    if CurEpoch <> StartEpoch then
    begin
      FOwner.WorkerClearBuffer;
      Break;
    end;
    if FOwner.WorkerDrained then
      Break;
    Sleep(15);
  end;
end;

procedure TYutaniTtsWorkerThread.Execute;
var
  Text: string;
begin
  while not FOwner.FShutdown do
  begin
    WaitForSingleObject(FOwner.FWakeup, 100);

    while (not FOwner.FShutdown) do
    begin
      // dequeue one utterance
      EnterCriticalSection(FOwner.FQueueLock);
      try
        if FOwner.FQueue.Count = 0 then
          Text := ''
        else
        begin
          Text := FOwner.FQueue[0];
          FOwner.FQueue.Delete(0);
        end;
      finally
        LeaveCriticalSection(FOwner.FQueueLock);
      end;

      if Text = '' then
        Break;

      FOwner.Speaking := True;
      FOwner.WorkerFireStart(Text);
      try
        if FOwner.EngineKind = tekSherpaPiper then
          SpeakViaSherpa(Text)
        else
          SpeakViaSapi(Text);
      except
        on E: Exception do
          FOwner.DoError(E.Message);
      end;
      FOwner.Amplitude := 0.0;
      FOwner.Speaking := False;
      FOwner.WorkerFireEnd(Text);
    end;
  end;
end;

{##############################################################################}
{# Class-level sherpa DLL management                                          #}
{##############################################################################}

class constructor TYutaniPiperTTS.ClassCreate;
begin
  FModule := 0;
  FModuleLoaded := False;
  FModuleStatus := '';
  InitializeCriticalSection(FModuleLock);
end;

class destructor TYutaniPiperTTS.ClassDestroy;
begin
  // The probe handle from EnsureModuleLoaded is intentionally NOT freed:
  // our delayed bridge imports resolve against this loaded module;
  // unloading it here would pull the DLL out from under the bridge.
  // Instances release their bridge TTS via SherpaBridge_Shutdown in
  // their own destructor. Windows frees the module at process exit.
  FModule := 0;
  FModuleLoaded := False;
  DeleteCriticalSection(FModuleLock);
end;

class procedure TYutaniPiperTTS.EnsureModuleLoaded;
var
  OldMode: Cardinal;
  Probe: THandle;
  BridgeInExe, BridgeInSub: Boolean;
  SherpaInExe, SherpaInSub, OnnxRtInExe, OnnxRtInSub: Boolean;

  { "EXE folder", "sherpa\ subfolder", "both" or "missing" for the
    diagnosis text above. }

  function DllLocationText(AInExe, AInSub: Boolean): string;
  begin
    if AInExe and AInSub then
      Result := 'in both the EXE folder and sherpa\'
    else if AInExe then
      Result := 'in the EXE folder'
    else if AInSub then
      Result := 'in sherpa\'
    else
      Result := 'MISSING';
  end;

begin
  if FModuleLoaded then
    Exit;
  EnterCriticalSection(FModuleLock);
  try
    if FModuleLoaded then
      Exit;

    // Our five bridge functions are 'delayed' imports: the OS loader
    // resolves 'sherpa_tts_bridge.dll' on the FIRST call. So before
    // anything sherpa-ish happens we put the 'sherpa\' subfolder into
    // the DLL search path. SetDllDirectoryW also lets Windows resolve
    // the DLLs the bridge itself depends on (sherpa-onnx-c-api.dll,
    // onnxruntime.dll - they must sit NEXT TO the bridge in sherpa\).
    //
    // IMPORTANT: the directory stays registered for the process lifetime.
    // SetDllDirectoryW REPLACES the previous entry, so we register the
    // sherpa subfolder once and NEVER reset it to nil afterwards - the
    // delayed import resolver may run at any later time (first Speak).
    //
    // Availability probe: a plain LoadLibraryA of the BRIDGE. It only
    // ANSWERS "is the DLL there (with its dependency chain)"; the real
    // binding happens through the delayed loader when SherpaBridge_Init
    // first calls into the DLL, re-using the same search path we set
    // here. Loading the bridge also pulls in sherpa-onnx-c-api.dll +
    // onnxruntime.dll through the bridge's static imports - so a
    // successful probe proves the WHOLE chain resolves.
    //
    // Pre-flight diagnosis: report WHERE the bridge, the sherpa DLL and
    // onnxruntime.dll actually sit (EXE folder / sherpa subfolder /
    // nowhere), because "DLL not found" alone hides the common case of
    // onnxruntime.dll sitting in sherpa\ while sherpa-onnx-c-api.dll
    // sits in the EXE folder (or vice versa) - Windows only resolves
    // dependencies through ONE of those search paths per LoadLibrary call.
    BridgeInExe := FileExists(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + SHERPA_BRIDGE_DLL);
    BridgeInSub := FileExists(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'sherpa\' + SHERPA_BRIDGE_DLL);
    SherpaInExe := FileExists(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + SHERPA_LIB);
    SherpaInSub := FileExists(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'sherpa\' + SHERPA_LIB);
    OnnxRtInExe := FileExists(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'onnxruntime.dll');
    OnnxRtInSub := FileExists(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0))) + 'sherpa\onnxruntime.dll');
    OldMode := SetErrorMode(SEM_FAILCRITICALERRORS);
    try
      SetDllDirectoryW(PChar(IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)) + 'sherpa')));
      Probe := LoadLibraryA(SHERPA_BRIDGE_DLL);
    finally
      SetErrorMode(OldMode);
    end;

    if Probe = 0 then
    begin
      FModuleStatus := Format('"%s" not found or not loadable (Win32 error %d). ' + 'Searched the EXE folder and the sherpa\ subfolder - place the ' + 'bridge DLL (plus sherpa-onnx-c-api.dll and onnxruntime.dll) there. ' + 'Diagnosis: %s %s, %s %s, %s %s.', [SHERPA_BRIDGE_DLL, GetLastError, SHERPA_BRIDGE_DLL, DllLocationText(BridgeInExe, BridgeInSub), SHERPA_LIB, DllLocationText(SherpaInExe, SherpaInSub), 'onnxruntime.dll', DllLocationText(OnnxRtInExe, OnnxRtInSub)]);
      FModule := 0;
      FModuleLoaded := True;
      Exit;
    end;

    // Bridge found: keep it in the process so our DELAYED imports resolve
    // against the very same module (LoadLibrary refcounting: the delayed
    // loader's own LoadLibrary hits the already-loaded module). Do NOT
    // FreeLibrary the probe - that would unload the DLL (and with it the
    // sherpa-onnx chain) again and the delayed loader would re-search.
    FModule := Probe;
    FModuleStatus := '';

    { Version probe through our own delayed import - the bridge module is
      loaded now, so SherpaBridge_Version resolves fine. The returned
      string stays DLL-owned; copy it to a Delphi string immediately.
      Any exception (never-initialized DLL entry etc.) -> 'unknown'. }
    try
      FLibraryVersion := string(AnsiString(SherpaBridge_Version()));
    except
      FLibraryVersion := 'unknown (version call failed)';
    end;
    FModuleLoaded := True;
  finally
    LeaveCriticalSection(FModuleLock);
  end;
end;

function SherpaTtsLibraryAvailable: Boolean;
begin
  TYutaniPiperTTS.EnsureModuleLoaded;
  Result := TYutaniPiperTTS.FModule <> 0;
end;

function SherpaTtsLibraryStatus: string;
begin
  TYutaniPiperTTS.EnsureModuleLoaded;
  Result := TYutaniPiperTTS.FModuleStatus;
end;

function SherpaTtsLibraryVersion: string;
begin
  // EnsureModuleLoaded already probed the bridge and cached the version
  // string (via SherpaBridge_Version, try..except-guarded there). The
  // direct call would raise through the delayed import when no bridge is
  // installed - so we only read the cached value here.
  TYutaniPiperTTS.EnsureModuleLoaded;
  Result := TYutaniPiperTTS.FLibraryVersion;
end;

{##############################################################################}
{# Custom ma_data_source callbacks (called from the MiniAudio mixer thread)    #}
{##############################################################################}

function TtsDsRead(pDS: Pointer; pFramesOut: Pointer; frameCount: UInt64; pFramesRead: PUInt64): Integer; cdecl;
{ Feeds samples from the ring buffer. IMPORTANT: never reports the end of the
  stream - missing frames are delivered as silence so the permanent voice
  sound keeps playing (miniaudio treats "0 frames read" as end-of-stream and
  would stop the sound otherwise). }
var
  DS: PYutaniTtsDataSource;
  TTS: TYutaniPiperTTS;
  Frames, Avail, Chunk, Src, Done, Cap: Integer;
  Dst: PSingle;
begin
  DS := PYutaniTtsDataSource(pDS);
  TTS := TYutaniPiperTTS(DS^.Owner);
  Frames := Integer(frameCount);
  Dst := PSingle(pFramesOut);

  if Frames > 0 then
    FillChar(Dst^, Frames * SizeOf(Single), 0); // default: silence

  EnterCriticalSection(TTS.FPlayLock);
  try
    Avail := Integer(TTS.FTotalAppended - TTS.FTotalRead); // frames (mono)
    if Avail > Frames then
      Avail := Frames;
    if (Avail > 0) and (Length(TTS.FSamples) > 0) then
    begin
      // copy out (ring); may wrap at the end of the storage array
      Cap := Length(TTS.FSamples);
      Src := Integer(TTS.FTotalRead mod UInt64(Cap));
      Done := 0;
      while Done < Avail do
      begin
        Chunk := Cap - Src;
        if Chunk > Avail - Done then
          Chunk := Avail - Done;
        Move(TTS.FSamples[Src], (Dst + Done)^, Chunk * SizeOf(Single));
        TTS.FTotalRead := TTS.FTotalRead + UInt64(Chunk);
        Done := Done + Chunk;
        Src := 0;
      end;
    end;
    // smoothed RMS envelope for the mouth (attack fast, release slow)
    TTS.UpdateAmplitude(Dst, Frames);
  finally
    LeaveCriticalSection(TTS.FPlayLock);
  end;

  { pFramesRead may be nil (miniaudio calls the reader with a NULL out
    counter in some paths) - writing through it would AV instantly. }
  if pFramesRead <> nil then
    pFramesRead^ := frameCount; // ALWAYS the requested count
  Result := MA_SUCCESS;         // never MA_AT_END
end;

function TtsDsSeek(pDS: Pointer; frameIndex: UInt64): Integer; cdecl;
begin
  Result := MA_NOT_IMPLEMENTED;
end;

function TtsDsGetDataFormat(pDS: Pointer; pFormat: PCardinal; pChannels: PCardinal; pSampleRate: PCardinal; pChannelMap: Pointer; channelMapCap: NativeUInt): Integer; cdecl;
var
  DS: PYutaniTtsDataSource;
  TTS: TYutaniPiperTTS;
begin
  DS := PYutaniTtsDataSource(pDS);
  TTS := TYutaniPiperTTS(DS^.Owner);
  if pFormat <> nil then
    pFormat^ := MA_FORMAT_F32;
  if pChannels <> nil then
    pChannels^ := 1; // mono
  if pSampleRate <> nil then
    pSampleRate^ := Cardinal(TTS.FDataSourceSampleRate);
  if (pChannelMap <> nil) and (channelMapCap > 0) then
    PCardinal(pChannelMap)^ := 1; // MA_CHANNEL_MONO
  Result := MA_SUCCESS;
end;

function TtsDsGetCursor(pDS: Pointer; pCursor: PUInt64): Integer; cdecl;
var
  DS: PYutaniTtsDataSource;
  TTS: TYutaniPiperTTS;
begin
  DS := PYutaniTtsDataSource(pDS);
  TTS := TYutaniPiperTTS(DS^.Owner);
  if pCursor <> nil then
    pCursor^ := TTS.FTotalRead;
  Result := MA_SUCCESS;
end;

function TtsDsGetLength(pDS: Pointer; pLength: PUInt64): Integer; cdecl;
begin
  if pLength <> nil then
    pLength^ := 0; // unknown / endless
  Result := MA_NOT_IMPLEMENTED;
end;

function TtsDsSetLooping(pDS: Pointer; isLooping: Integer): Integer; cdecl;
begin
  Result := MA_SUCCESS; // accepted, ignored
end;

var
  // Single shared vtable - state lives in the data source object.
  GTtsDataSourceVtable: TMaDataSourceVtable;

{##############################################################################}
{# TYutaniPiperTTS                                                            #}
{##############################################################################}

constructor TYutaniPiperTTS.Create;
begin
  inherited Create;

  FEngineKind := tekUninitialized;
  FEngine := nil;
  FSound := nil;
  FDataSourceSampleRate := 22050; // piper default, corrected in SetupPiperVoice

  FShutdown := False;
  FCancelSpeak := False;
  FCancelEpoch := 0;
  FSpeaking := False;
  FAmplitude := 0.0;

  InitializeCriticalSection(FQueueLock);
  FQueue := TStringList.Create;

  InitializeCriticalSection(FPlayLock);
  SetLength(FSamples, 0);
  FTotalAppended := 0;
  FTotalRead := 0;

  // Piper defaults (see sherpa-onnx piper examples)
  FModelPath := '';
  FLexiconPath := '';
  FTokensPath := '';
  FEspeakDataDir := '';
  FDictDir := '';
  FRuleFsts := '';
  FNoiseScale := PIPER_DEFAULT_NOISE_SCALE;
  FNoiseScaleW := PIPER_DEFAULT_NOISE_SCALE_W;
  FLengthScale := PIPER_DEFAULT_LENGTH_SCALE;
  FNumThreads := PIPER_DEFAULT_NUM_THREADS;
  FDebug := 1;
  FProvider := 'cpu';
  FMaxNumSentences := PIPER_DEFAULT_MAX_SENTENCES;
  FSilenceScale := PIPER_DEFAULT_SILENCE_SCALE;
  FSpeakerId := 0;
  FSpeed := 1.0;
  FSapiRate := 0;
  FSapiVolume := 100;

  FWakeup := CreateEvent(nil, False, False, nil);

  // data source: static vtable + base defaults
  FillChar(GTtsDataSourceVtable, SizeOf(GTtsDataSourceVtable), 0);
  GTtsDataSourceVtable.onRead := TtsDsRead;
  GTtsDataSourceVtable.onSeek := TtsDsSeek;
  GTtsDataSourceVtable.onGetDataFormat := TtsDsGetDataFormat;
  GTtsDataSourceVtable.onGetCursor := TtsDsGetCursor;
  GTtsDataSourceVtable.onGetLength := TtsDsGetLength;
  GTtsDataSourceVtable.onSetLooping := TtsDsSetLooping;
  GTtsDataSourceVtable.flags := 0; // range/loop handled by miniaudio defaults

  FillChar(FDataSource, SizeOf(FDataSource), 0);
  FDataSource.Base.vtable := @GTtsDataSourceVtable;
  FDataSource.Base.rangeBegInFrames := 0;
  FDataSource.Base.rangeEndInFrames := UInt64(-1); // unranged
  FDataSource.Base.loopBegInFrames := 0;
  FDataSource.Base.loopEndInFrames := UInt64(-1);
  FDataSource.Base.isLooping := 0;
  FDataSource.Owner := Self;

  FWorker := TYutaniTtsWorkerThread.Create(Self);
end;

destructor TYutaniPiperTTS.Destroy;
begin
  // stop the worker first (it references us)
  FShutdown := True;
  SetEvent(FWakeup);
  if FWorker <> nil then
  begin
    FWorker.Terminate;
    FWorker.WaitFor;
    FreeAndNil(FWorker);
  end;

  // free the MiniAudio voice sound (must happen on the engine thread; the
  // class contract says the owner destroys the engine AFTER the TTS object)
  if FSound <> nil then
  begin
    ma_sound_uninit(FSound);
    FreeMem(FSound);
    FSound := nil;
  end;

  { Release the bridge TTS (frees the sherpa-onnx objects inside the FPC
    DLL). try..except: with 'delayed' imports the call raises when the
    bridge DLL was never loaded - setup fell back to SAPI in that case,
    so there is simply nothing to shut down. }
  if FEngineKind = tekSherpaPiper then
  begin
    try
      SherpaBridge_Shutdown;
    except
      // bridge DLL never loaded (delayed import) - nothing to shut down
    end;
  end;

  if FWakeup <> 0 then
  begin
    CloseHandle(FWakeup);
    FWakeup := 0;
  end;

  FreeAndNil(FQueue);
  DeleteCriticalSection(FQueueLock);
  DeleteCriticalSection(FPlayLock);

  inherited;
end;

function TYutaniPiperTTS.GetSampleRate: Integer;
begin
  Result := FDataSourceSampleRate;
end;

procedure TYutaniPiperTTS.SetModelPath(const Value: string);
begin
  FModelPath := Value;
end;

procedure TYutaniPiperTTS.UpdateAmplitude(const ABuffer: PSingle; AFrames: Integer);
{ Called from the data source read (mixer thread), inside FPlayLock.
  Computes a smoothed RMS envelope over the mixed output frames. }
const
  ATTACK = 0.55;  // fast open
  RELEASE = 0.12; // slow close
var
  I: Integer;
  Sum: Double;
  Rms, Target: Single;
begin
  if (ABuffer = nil) or (AFrames <= 0) then
  begin
    FAmplitude := FAmplitude * (1.0 - RELEASE);
    Exit;
  end;

  Sum := 0.0;
  for I := 0 to AFrames - 1 do
    Sum := Sum + ABuffer[I] * ABuffer[I];
  Rms := Sqrt(Sum / AFrames);

  // normalize: piper voices rarely exceed ~0.35 RMS on speech
  Target := Min(1.0, Rms * 3.0);

  if Target > FAmplitude then
    FAmplitude := FAmplitude + (Target - FAmplitude) * ATTACK
  else
    FAmplitude := FAmplitude + (Target - FAmplitude) * RELEASE;
end;

procedure TYutaniPiperTTS.WorkerAppendSamples(const ASamples: PSingle; ACount: Integer; ASampleRate: Integer);
{ Worker thread: appends generated samples to the ring buffer, growing it as
  needed. Ring positions are derived from the absolute counters
  (FTotalAppended / FTotalRead), so reader and writer stay consistent without
  separate index bookkeeping. Samples at a different rate than the data
  source rate are rejected with an OnError note (piper always generates the
  model's fixed rate, so in practice this never triggers). }
var
  Used, Needed, Chunk, Offs, Dst: Integer;
begin
  if (ASamples = nil) or (ACount <= 0) then
    Exit;

  if ASampleRate <> FDataSourceSampleRate then
  begin
    DoError(Format('TTS sample rate %d does not match data source rate %d - ' + 'call SetupPiperVoice before AttachEngine.', [ASampleRate, FDataSourceSampleRate]));
    Exit;
  end;

  EnterCriticalSection(FPlayLock);
  try
    Used := Integer(FTotalAppended - FTotalRead);

    // capacity: used data + the new utterance + 50% headroom, 4096-aligned
    Needed := (((Used + ACount) * 3) div 2 + 4095) and not 4095;
    if Needed < 8192 then
      Needed := 8192;
    if Needed > Length(FSamples) then
      SetLength(FSamples, Needed);
    if Length(FSamples) = 0 then
      Exit; // out of memory guard (SetLength failed silently)

    // copy in (ring); the buffer always has room because it was sized above
    Offs := 0;
    while Offs < ACount do
    begin
      Dst := Integer(FTotalAppended mod UInt64(Length(FSamples)));
      Chunk := Length(FSamples) - Dst;
      if Chunk > ACount - Offs then
        Chunk := ACount - Offs;
      Move((ASamples + Offs)^, FSamples[Dst], Chunk * SizeOf(Single));
      FTotalAppended := FTotalAppended + UInt64(Chunk);
      Offs := Offs + Chunk;
    end;
  finally
    LeaveCriticalSection(FPlayLock);
  end;
end;

procedure TYutaniPiperTTS.WorkerClearBuffer;
begin
  EnterCriticalSection(FPlayLock);
  try
    FTotalAppended := 0;
    FTotalRead := 0;
    SetLength(FSamples, 0);
    FAmplitude := 0.0;
  finally
    LeaveCriticalSection(FPlayLock);
  end;
end;

function TYutaniPiperTTS.WorkerDrained: Boolean;
begin
  EnterCriticalSection(FPlayLock);
  try
    Result := FTotalAppended = FTotalRead;
  finally
    LeaveCriticalSection(FPlayLock);
  end;
end;

procedure TYutaniPiperTTS.WorkerSetSpeaking(AValue: Boolean);
begin
  FSpeaking := AValue;
end;

procedure TYutaniPiperTTS.WorkerFireStart(const AText: string);
begin
  if Assigned(FOnSpeakStart) then
    FOnSpeakStart(Self, AText);
end;

procedure TYutaniPiperTTS.WorkerFireEnd(const AText: string);
begin
  if Assigned(FOnSpeakEnd) then
    FOnSpeakEnd(Self, AText);
end;

procedure TYutaniPiperTTS.DoError(const AMsg: string);
begin
  if Assigned(FOnError) then
    FOnError(Self, AMsg);
end;

procedure TYutaniPiperTTS.DoFallback(const AReason: string);
begin
  if Assigned(FOnFallback) then
    FOnFallback(Self, AReason);
end;

{##############################################################################}
{# Setup / engine attach / public speak API                                   #}
{##############################################################################}

function ToAnsiBuffer(const S: string; out Buffer: AnsiString): PAnsiChar;
{ Converts a Delphi string to a UTF-8 AnsiString; returns nil for '' so we
  can pass clean NULL pointers to the C API. }
begin
  if S = '' then
  begin
    Buffer := '';
    Result := nil;
  end
  else
  begin
    Buffer := AnsiString(UTF8Encode(S));
    Result := PAnsiChar(Buffer);
  end;
end;

function TYutaniPiperTTS.SetupPiperVoice(const AModelPath, ATokensPath, AEspeakDataDir: string; const ALexiconPath, ADictDir: string): Boolean;
var
  SampleRate: Integer;
  Reason: string;
  ModelBuf, TokensBuf, DataDirBuf, LexiconBuf, DictDirBuf: AnsiString;
  OldDir: string;

  { sherpa-onnx (onnxruntime file IO) prefers forward slashes: a plain
    'C:\models\voice.onnx' can fail deep inside the ORT loader and the
    generate call then fails. One shared normalization; the FileExists /
    DirectoryExists checks above keep the ORIGINAL Delphi backslash
    paths. The bridge expects UTF-8. }

  function FwdUtf8(const S: string; out Buffer: AnsiString): PAnsiChar;
  begin
    if S = '' then
    begin
      Buffer := '';
      Result := nil; // clean NULL for the C API
    end
    else
    begin
      Buffer := AnsiString(UTF8Encode(StringReplace(S, '\', '/', [rfReplaceAll])));
      Result := PAnsiChar(Buffer);
    end;
  end;

begin
  Result := False;

  if FEngineKind <> tekUninitialized then
  begin
    DoError('SetupPiperVoice called twice - create a new TYutaniPiperTTS ' + 'instance to change the voice.');
    Exit;
  end;

  // remember the paths (also used by the properties)
  FModelPath := AModelPath;
  FTokensPath := ATokensPath;
  FEspeakDataDir := AEspeakDataDir;
  FLexiconPath := ALexiconPath;
  FDictDir := ADictDir;

  // --- can we use the bridge at all? ---
  // Registers the 'sherpa\' subfolder in the DLL search path and probes
  // whether sherpa_tts_bridge.dll (plus its sherpa-onnx dependency chain)
  // is loadable. Our bridge imports are DELAYED, so the EXE started fine
  // either way - this check decides piper vs. SAPI BEFORE the first
  // delayed call raises.
  EnsureModuleLoaded;
  if FModule = 0 then
  begin
    FEngineKind := tekSapi;
    Reason := SherpaTtsLibraryStatus;
    DoFallback(Reason);
    Exit; // False -> caller knows SAPI is active
  end;

  // --- model files present? ---
  if (not FileExists(AModelPath)) or (not FileExists(ATokensPath)) then
  begin
    FEngineKind := tekSapi;
    Reason := Format('Piper model file not found: %s / %s', [AModelPath, ATokensPath]);
    DoFallback(Reason);
    Exit;
  end;
  if (AEspeakDataDir = '') and (ALexiconPath = '') then
  begin
    FEngineKind := tekSapi;
    Reason := 'Either the espeak-ng-data directory or a lexicon file is required.';
    DoFallback(Reason);
    Exit;
  end;
  if (AEspeakDataDir <> '') and (not DirectoryExists(AEspeakDataDir)) then
  begin
    FEngineKind := tekSapi;
    Reason := Format('espeak-ng-data directory not found: %s', [AEspeakDataDir]);
    DoFallback(Reason);
    Exit;
  end;

  // --- init the TTS inside the bridge ---
  // SherpaBridge_Init builds the sherpa-onnx config internally and returns
  // the model sample rate (> 0) on success. Any exception here (missing
  // DLL - delayed import -, model error, onnxruntime mismatch) lands in
  // the SAPI fallback - never crash the avatar. The bridge does its own
  // file IO relative to the current directory, so we switch to the model
  // folder around the call like before.
  OldDir := GetCurrentDir;
  SetCurrentDir(ExtractFileDir(AModelPath));
  try
    try
      SampleRate := SherpaBridge_Init(
        FwdUtf8(AModelPath, ModelBuf),
        FwdUtf8(ATokensPath, TokensBuf),
        FwdUtf8(AEspeakDataDir, DataDirBuf),
        FwdUtf8(ALexiconPath, LexiconBuf),
        FwdUtf8(ADictDir, DictDirBuf),
        FNoiseScale, FNoiseScaleW, FLengthScale, FSilenceScale,
        FNumThreads, FMaxNumSentences, Ord(FDebug <> 0));
    except
      on E: Exception do
      begin
        SampleRate := 0;
        Reason := 'SherpaBridge_Init raised (' + E.Message + ') - check the bridge DLL and the sherpa\ runtime DLLs.';
      end;
    end;
  finally
    SetCurrentDir(OldDir);
  end;

  if SampleRate <= 0 then
  begin
    if Reason = '' then
      Reason := 'SherpaBridge_Init failed (returned <= 0) - check the model files / onnxruntime DLL versions.';
    FEngineKind := tekSapi;
    DoFallback(Reason);
    Exit;
  end;

  FDataSourceSampleRate := SampleRate;
  FEngineKind := tekSherpaPiper;
  Result := True;
end;

procedure TYutaniPiperTTS.AttachEngine(AEngine: ma_engine);
const
  MA_SOUND_FLAG_NONE = 0;
var
  SoundSize: NativeUInt;
  HR: ma_result;
begin
  if AEngine = nil then
  begin
    DoError('AttachEngine: engine pointer is nil');
    Exit;
  end;
  FEngine := AEngine;
  if FEngineKind <> tekSherpaPiper then
    Exit; // SAPI mode does not need the MiniAudio engine

  // The permanent voice sound; MiniAudio4Delphi uses opaque pointers, so we
  // allocate the exact size ourselves. ma_sound_sizeof() can return 0 (or a
  // suspiciously small value) on DLL/build mismatches - GetMem(0) would hand
  // ma_sound_init_from_data_source a zero-byte buffer it happily writes
  // through. Floor at 16 KB, the same safe envelope the capture device uses
  // (sizeof(ma_sound) on Win64 is far below that).
  SoundSize := ma_sound_sizeof();
  if SoundSize < 16384 then
    SoundSize := 16384;
  GetMem(FSound, SoundSize);
  FillChar(FSound^, SoundSize, 0);

  HR := ma_sound_init_from_data_source(FEngine, @FDataSource, MA_SOUND_FLAG_NONE, nil { default group }, FSound);
  if HR <> MA_SUCCESS then
  begin
    DoError(Format('ma_sound_init_from_data_source failed: %d', [HR]));
    FreeMem(FSound);
    FSound := nil;
    Exit;
  end;

  // Permanent sound; never stopped. ma_sound_start is declared as a plain
  // PROCEDURE in MiniAudio4Delphi (no ma_result return available), so the
  // call cannot be checked here - the playback diagnosis in the pipeline
  // (ma_sound_is_playing + WAV probe right after AttachEngine) covers a
  // driver-side failed start instead.
  ma_sound_start(FSound);
end;

procedure TYutaniPiperTTS.Speak(const AText: string);
begin
  if FEngineKind = tekUninitialized then
  begin
    DoError('Speak called before SetupPiperVoice - ignoring.');
    Exit;
  end;
  if AText = '' then
    Exit;

  EnterCriticalSection(FQueueLock);
  try
    FQueue.Add(AText);
  finally
    LeaveCriticalSection(FQueueLock);
  end;
  SetEvent(FWakeup);
end;

procedure TYutaniPiperTTS.StopSpeaking;
begin
  // drop everything queued
  EnterCriticalSection(FQueueLock);
  try
    FQueue.Clear;
  finally
    LeaveCriticalSection(FQueueLock);
  end;

  // signal the running generation to abort + clear the playback buffer
  FCancelSpeak := True;
  Inc(FCancelEpoch);
  WorkerClearBuffer;
end;

function TYutaniPiperTTS.GetIsSpeaking: Boolean;
begin
  EnterCriticalSection(FQueueLock);
  try
    if FQueue.Count > 0 then
      Exit(True);
  finally
    LeaveCriticalSection(FQueueLock);
  end;
  Result := FSpeaking;
end;

end.

