unit Yutani.Raylib.ComputeShaderBase.OpenGL;

{*******************************************************************************
  RaylibCompute4Delphi - Windows OpenGL 4.3 compute backend.

  Hooks into Raylib's ACTIVE WGL context (wglGetCurrentContext <> 0) - no
  dummy window or second context is ever created. All OpenGL 4.3 entry
  points are resolved dynamically with wglGetProcAddress, falling back to
  GetProcAddress('opengl32.dll') for the GL 1.x core exports, the proven
  loader pattern of uDataSetGPUFilter.pas.

  Around every Bind/Unbind the unit flushes Raylib's internal render batch
  (rlDrawRenderBatchActive) and restores rlgl's default shader after the
  compute pass (rlSetShader(rlGetShaderIdDefault, rlGetShaderLocsDefault)),
  the same state-sync discipline as Yutani.Render.Gras.pas, so standard
  Raylib drawing (DrawTexture, DrawFPS, ...) keeps working unmodified.

  Public API (identical on every backend):
    TRaylibComputeShader  - LoadFromSource/LoadFromFile, Bind/Unbind,
                            SetInt/SetFloat/SetVec2/3/4/SetMat4 (cached
                            uniforms), BindImageTexture, Dispatch,
                            MemoryBarrier.
    TRaylibSSBO<T>        - generic typed SSBO from the base unit.

  Registers itself as backend 'OpenGL' with the base unit factory at unit
  initialization; application code just calls InitRaylibCompute after
  InitWindow.
*******************************************************************************}

interface

uses
  System.SysUtils,
  System.Generics.Collections,
  Winapi.Windows,
  System.Classes, Raylib,
  rlgl,
  Yutani.Raylib.ComputeShaderBase;

{ GL constants needed by users of this unit; values verified against the
  Khronos glcorearb.h registry. The GL-aligned usage/barrier/access/format
  constants for the public API defaults live in the base unit. }
const
  GL_COMPUTE_SHADER                     = $91B9;
  GL_COMPILE_STATUS                     = $8B81;
  GL_LINK_STATUS                        = $8B82;
  GL_INFO_LOG_LENGTH                    = $8B84;
  GL_TRUE                               = 1;
  GL_FALSE                              = 0;
  GL_NO_ERROR                           = 0;

  GL_SHADER_STORAGE_BUFFER              = $90D2;
  GL_SHADER_STORAGE_BARRIER_BIT         = $00002000;
  GL_SHADER_IMAGE_ACCESS_BARRIER_BIT    = $00000020;
  GL_BUFFER_UPDATE_BARRIER_BIT          = $00000200;

  GL_STREAM_DRAW                        = $88E0;
  GL_STATIC_DRAW                        = $88E4;
  GL_DYNAMIC_DRAW                       = $88E8;
  GL_DYNAMIC_COPY                       = $88EA;

  GL_MAP_READ_BIT                        = $0001;
  GL_MAP_WRITE_BIT                       = $0002;
  GL_MAP_INVALIDATE_BUFFER_BIT           = $0008;

  GL_READ_ONLY                           = $88B8;
  GL_WRITE_ONLY                          = $88B9;
  GL_READ_WRITE                          = $88BA;

  GL_RGBA8                               = $8058;
  GL_TEXTURE_2D                          = $0DE1;

  GL_MAX_COMPUTE_WORK_GROUP_COUNT        = $91BE;
  GL_MAX_COMPUTE_WORK_GROUP_SIZE         = $91BF;
  GL_MAX_COMPUTE_WORK_GROUP_INVOCATIONS  = $90EB;
  GL_MAX_SHADER_STORAGE_BLOCK_SIZE       = $90C0;
  GL_MAX_IMAGE_UNITS                     = $88F2;

type
  { Concrete OpenGL 4.3 compute shader program. }
  TRaylibComputeShader = class(TComputeShaderBase)
  private
    FProgram: Cardinal;
    FUniformCache: TDictionary<string, Integer>; // name -> location
    function GetUniformLocation(const AName: string): Integer;
    function CompileAndLink(const ASource: UTF8String; out AError: string): Boolean;
    procedure ReleaseProgram;
  public
    constructor Create;
    destructor Destroy; override;

    function LoadFromSource(const AGlslSource: string): Boolean; override;
    function LoadFromFile(const AFileName: string): Boolean; override;

    procedure Bind; override;
    procedure Unbind; override;

    function SetInt(const AName: string; AValue: Integer): Boolean; override;
    function SetFloat(const AName: string; AValue: Single): Boolean; override;
    function SetVec2(const AName: string; AX, AY: Single): Boolean; override;
    function SetVec3(const AName: string; AX, AY, AZ: Single): Boolean; override;
    function SetVec4(const AName: string; AX, AY, AZ, AW: Single): Boolean; override;
    function SetMat4(const AName: string; const AValue: array of Single): Boolean; override;

    function BindImageTexture(AUnit: Cardinal; ATextureId: Cardinal;
      AFormat: Cardinal = GL_RGBA8;
      AAccess: Cardinal = GL_WRITE_ONLY): Boolean; override;
    function BindImageTextureRC(AUnit: Cardinal; ATextureId: Cardinal;
      AFormat: TRCImageFormat = rcifRGBA8;
      AAccess: TRCImageAccess = rciaWriteOnly): Boolean;

    procedure Dispatch(AGroupsX: Cardinal; AGroupsY: Cardinal = 1;
      AGroupsZ: Cardinal = 1); override;

    procedure MemoryBarrier(ABarriers: Cardinal = GL_SHADER_STORAGE_BARRIER_BIT or
      GL_SHADER_IMAGE_ACCESS_BARRIER_BIT); override;

    { GL program object name (0 before a successful Load). }
    property ProgramId: Cardinal read FProgram;
  end;

  { Concrete OpenGL shader storage buffer backing TRaylibSSBO<T>. }
  TRCBufferOpenGL = class(TComputeBufferBase)
  private
    FBufferId: Cardinal; // GL buffer object name
  public
    constructor Create;
    destructor Destroy; override;

    procedure Allocate(ACount: Integer; AUsage: Cardinal); override;
    procedure Bind(ABindingIndex: Cardinal); override;
    procedure Upload(const AData); override;
    procedure UploadSlice(AStartIndex, ACount: Integer; const AData); override;
    procedure Download(AStartIndex, ACount: Integer; out AData); override;
    function MapWrite: Pointer; override;
    procedure Unmap; override;

    { GL buffer object name (0 before Allocate). }
    property BufferId: Cardinal read FBufferId;
  end;

{ Returns True when the OpenGL 4.3 compute entry points are loaded and a
  WGL context is current (call after InitWindow). }
function RaylibComputeOpenGLReady: Boolean;

{ Exposes two raw GL entry points for advanced use by other units. }
function GL_RL_GetError: Cardinal;

function wglGetProcAddress(lpszProc: LPCSTR): Pointer; stdcall; external 'opengl32.dll';
function wglGetCurrentContext: HGLRC; stdcall; external 'opengl32.dll';


implementation





type
  { Entry point signatures - the GL 4.3 compute set plus the GL 1.x helpers
    this unit needs. stdcall matches the Windows GL ABI. }
  TPFN_glCreateShader         = function(shaderType: Cardinal): Cardinal; stdcall;
  TPFN_glShaderSource         = procedure(shader: Cardinal; count: Integer; str: PPAnsiChar; len: PInteger); stdcall;
  TPFN_glCompileShader       = procedure(shader: Cardinal); stdcall;
  TPFN_glGetShaderiv         = procedure(shader: Cardinal; pname: Cardinal; params: PInteger); stdcall;
  TPFN_glGetShaderInfoLog    = procedure(shader: Cardinal; bufSize: Integer; length: PInteger; infoLog: PAnsiChar); stdcall;
  TPFN_glCreateProgram       = function: Cardinal; stdcall;
  TPFN_glAttachShader        = procedure(programObj: Cardinal; shader: Cardinal); stdcall;
  TPFN_glLinkProgram         = procedure(programObj: Cardinal); stdcall;
  TPFN_glGetProgramiv        = procedure(programObj: Cardinal; pname: Cardinal; params: PInteger); stdcall;
  TPFN_glGetProgramInfoLog  = procedure(programObj: Cardinal; bufSize: Integer; length: PInteger; infoLog: PAnsiChar); stdcall;
  TPFN_glUseProgram          = procedure(programObj: Cardinal); stdcall;
  TPFN_glDeleteProgram       = procedure(programObj: Cardinal); stdcall;
  TPFN_glDeleteShader        = procedure(shader: Cardinal); stdcall;
  TPFN_glDispatchCompute     = procedure(num_groups_x, num_groups_y, num_groups_z: Cardinal); stdcall;
  TPFN_glMemoryBarrier       = procedure(barriers: Cardinal); stdcall;
  TPFN_glGenBuffers          = procedure(n: Integer; buffers: PCardinal); stdcall;
  TPFN_glDeleteBuffers       = procedure(n: Integer; buffers: PCardinal); stdcall;
  TPFN_glBindBuffer          = procedure(target: Cardinal; buffer: Cardinal); stdcall;
  TPFN_glBufferData          = procedure(target: Cardinal; size: NativeInt; data: Pointer; usage: Cardinal); stdcall;
  TPFN_glBufferSubData       = procedure(target: Cardinal; offset: NativeInt; size: NativeInt; data: Pointer); stdcall;
  TPFN_glBindBufferBase      = procedure(target: Cardinal; index: Cardinal; buffer: Cardinal); stdcall;
  TPFN_glMapBufferRange      = function(target: Cardinal; offset: NativeInt; length: NativeInt; access: Cardinal): Pointer; stdcall;
  TPFN_glUnmapBuffer         = function(target: Cardinal): Byte; stdcall;
  TPFN_glBindImageTexture    = procedure(unit_: Cardinal; texture: Cardinal; level: Integer; layered: Byte; layer: Integer; access: Cardinal; format: Cardinal); stdcall;
  TPFN_glGetUniformLocation  = function(programObj: Cardinal; name: PAnsiChar): Integer; stdcall;
  TPFN_glUniform1i           = procedure(location: Integer; v: Integer); stdcall;
  TPFN_glUniform1f           = procedure(location: Integer; v: Single); stdcall;
  TPFN_glUniform2f           = procedure(location: Integer; x: Single; y: Single); stdcall;
  TPFN_glUniform3f           = procedure(location: Integer; x, y, z: Single); stdcall;
  TPFN_glUniform4f           = procedure(location: Integer; x, y, z, w: Single); stdcall;
  TPFN_glUniformMatrix4fv    = procedure(location: Integer; count: Integer; transpose: Byte; value: PSingle); stdcall;
  TPFN_glGetIntegeri_v       = procedure(target: Cardinal; index: Cardinal; data: PInteger); stdcall;
  TPFN_glGetIntegerv         = procedure(pname: Cardinal; params: PInteger); stdcall;
  TPFN_glGetError            = function: Cardinal; stdcall;
  TPFN_glGetBufferSubData    = procedure(target: Cardinal; offset: NativeInt; size: NativeInt; data: Pointer); stdcall;

var
  glCreateShader: TPFN_glCreateShader = nil;
  glShaderSource: TPFN_glShaderSource = nil;
  glCompileShader: TPFN_glCompileShader = nil;
  glGetShaderiv: TPFN_glGetShaderiv = nil;
  glGetShaderInfoLog: TPFN_glGetShaderInfoLog = nil;
  glCreateProgram: TPFN_glCreateProgram = nil;
  glAttachShader: TPFN_glAttachShader = nil;
  glLinkProgram: TPFN_glLinkProgram = nil;
  glGetProgramiv: TPFN_glGetProgramiv = nil;
  glGetProgramInfoLog: TPFN_glGetProgramInfoLog = nil;
  glUseProgram: TPFN_glUseProgram = nil;
  glDeleteProgram: TPFN_glDeleteProgram = nil;
  glDeleteShader: TPFN_glDeleteShader = nil;
  glDispatchCompute: TPFN_glDispatchCompute = nil;
  glMemoryBarrier: TPFN_glMemoryBarrier = nil;
  glGenBuffers: TPFN_glGenBuffers = nil;
  glDeleteBuffers: TPFN_glDeleteBuffers = nil;
  glBindBuffer: TPFN_glBindBuffer = nil;
  glBufferData: TPFN_glBufferData = nil;
  glBufferSubData: TPFN_glBufferSubData = nil;
  glBindBufferBase: TPFN_glBindBufferBase = nil;
  glMapBufferRange: TPFN_glMapBufferRange = nil;
  glUnmapBuffer: TPFN_glUnmapBuffer = nil;
  glBindImageTexture: TPFN_glBindImageTexture = nil;
  glGetUniformLocation: TPFN_glGetUniformLocation = nil;
  glUniform1i: TPFN_glUniform1i = nil;
  glUniform1f: TPFN_glUniform1f = nil;
  glUniform2f: TPFN_glUniform2f = nil;
  glUniform3f: TPFN_glUniform3f = nil;
  glUniform4f: TPFN_glUniform4f = nil;
  glUniformMatrix4fv: TPFN_glUniformMatrix4fv = nil;
  glGetIntegeri_v: TPFN_glGetIntegeri_v = nil;
  glGetIntegerv: TPFN_glGetIntegerv = nil;
  glGetError: TPFN_glGetError = nil;
  glGetBufferSubData: TPFN_glGetBufferSubData = nil;

  GLEntriesLoaded: Boolean = False;

{ Resolve one entry point: wglGetProcAddress first (GL 2+ exports live in
  the driver ICD), GetProcAddress(opengl32.dll) as fallback (GL 1.x core
  exports). Returns nil when both fail. }

function GetProcGL(const AName: AnsiString): Pointer;
begin
  Result := wglGetProcAddress(PAnsiChar(AName));
  if Result = nil then
    Result := GetProcAddress(GetModuleHandleA('opengl32.dll'), PAnsiChar(AName));
end;

function LoadOpenGL43EntryPoints: Boolean;
begin
  if GLEntriesLoaded then
    Exit(True);

  glCreateShader := GetProcGL('glCreateShader');
  glShaderSource := GetProcGL('glShaderSource');
  glCompileShader := GetProcGL('glCompileShader');
  glGetShaderiv := GetProcGL('glGetShaderiv');
  glGetShaderInfoLog := GetProcGL('glGetShaderInfoLog');
  glCreateProgram := GetProcGL('glCreateProgram');
  glAttachShader := GetProcGL('glAttachShader');
  glLinkProgram := GetProcGL('glLinkProgram');
  glGetProgramiv := GetProcGL('glGetProgramiv');
  glGetProgramInfoLog := GetProcGL('glGetProgramInfoLog');
  glUseProgram := GetProcGL('glUseProgram');
  glDeleteProgram := GetProcGL('glDeleteProgram');
  glDeleteShader := GetProcGL('glDeleteShader');
  glDispatchCompute := GetProcGL('glDispatchCompute');
  glMemoryBarrier := GetProcGL('glMemoryBarrier');
  glGenBuffers := GetProcGL('glGenBuffers');
  glDeleteBuffers := GetProcGL('glDeleteBuffers');
  glBindBuffer := GetProcGL('glBindBuffer');
  glBufferData := GetProcGL('glBufferData');
  glBufferSubData := GetProcGL('glBufferSubData');
  glBindBufferBase := GetProcGL('glBindBufferBase');
  glMapBufferRange := GetProcGL('glMapBufferRange');
  glUnmapBuffer := GetProcGL('glUnmapBuffer');
  glBindImageTexture := GetProcGL('glBindImageTexture');
  glGetUniformLocation := GetProcGL('glGetUniformLocation');
  glUniform1i := GetProcGL('glUniform1i');
  glUniform1f := GetProcGL('glUniform1f');
  glUniform2f := GetProcGL('glUniform2f');
  glUniform3f := GetProcGL('glUniform3f');
  glUniform4f := GetProcGL('glUniform4f');
  glUniformMatrix4fv := GetProcGL('glUniformMatrix4fv');
  glGetIntegeri_v := GetProcGL('glGetIntegeri_v');
  glGetIntegerv := GetProcGL('glGetIntegerv');
  glGetError := GetProcGL('glGetError');
  glGetBufferSubData := GetProcGL('glGetBufferSubData');

  { A current WGL context is mandatory: wglGetProcAddress only resolves
    driver ICD exports while a context is bound. Raylib's own context
    qualifies - no dummy window is ever created. }
  GLEntriesLoaded := (wglGetCurrentContext <> 0)
    and Assigned(glCreateShader)
    and Assigned(glShaderSource)
    and Assigned(glCompileShader)
    and Assigned(glGetShaderiv)
    and Assigned(glGetShaderInfoLog)
    and Assigned(glCreateProgram)
    and Assigned(glAttachShader)
    and Assigned(glLinkProgram)
    and Assigned(glGetProgramiv)
    and Assigned(glGetProgramInfoLog)
    and Assigned(glUseProgram)
    and Assigned(glDeleteProgram)
    and Assigned(glDeleteShader)
    and Assigned(glDispatchCompute)
    and Assigned(glMemoryBarrier)
    and Assigned(glGenBuffers)
    and Assigned(glDeleteBuffers)
    and Assigned(glBindBuffer)
    and Assigned(glBufferData)
    and Assigned(glBufferSubData)
    and Assigned(glBindBufferBase)
    and Assigned(glMapBufferRange)
    and Assigned(glUnmapBuffer)
    and Assigned(glBindImageTexture)
    and Assigned(glGetUniformLocation)
    and Assigned(glUniform1i)
    and Assigned(glUniform1f)
    and Assigned(glUniform2f)
    and Assigned(glUniform3f)
    and Assigned(glUniform4f)
    and Assigned(glUniformMatrix4fv)
    and Assigned(glGetIntegeri_v)
    and Assigned(glGetIntegerv)
    and Assigned(glGetError)
    and Assigned(glGetBufferSubData);
  Result := GLEntriesLoaded;
end;

function RaylibComputeOpenGLReady: Boolean;
begin
  Result := GLEntriesLoaded and (wglGetCurrentContext <> 0);
end;

function GL_RL_GetError: Cardinal;
begin
  if not GLEntriesLoaded then
    Exit(GL_NO_ERROR);
  Result := glGetError();
end;

{ -------------------------------------------------------------------------- }
{ Backend registration: Supported / Init / Shutdown + factories                }
{ -------------------------------------------------------------------------- }

function RCOpenGLBackendSupported: Boolean;
begin
  { Supported when Raylib's WGL context is current and the GL 4.3 compute
    entry point set resolves (glDispatchCompute implies >= 4.3 or ARB
    compute support). }
  Result := (wglGetCurrentContext <> 0) and LoadOpenGL43EntryPoints;
end;

{ Forward declarations of the object factories so the Init routine below
  can reference them before their implementation bodies. }
function RCOpenGLCreateShader: TComputeShaderBase; forward;
function RCOpenGLCreateBuffer: TComputeBufferBase; forward;

function RCOpenGLBackendInit: Boolean;
var
  LocalCaps: TRCComputeCaps;
  V: array[0..2] of Integer;
  I: Integer;
begin
  if not LoadOpenGL43EntryPoints then
    Exit(False);

  { Query the hardware limits so dispatches can be validated client-side.
    glGetIntegeri_v enumerates X, Y, Z via the index argument for both the
    work group count and size targets. }
  LocalCaps := Default(TRCComputeCaps);
  for I := 0 to 2 do
    glGetIntegeri_v(GL_MAX_COMPUTE_WORK_GROUP_COUNT, Cardinal(I), @V[I]);
  LocalCaps.MaxWorkGroupCountX := V[0];
  LocalCaps.MaxWorkGroupCountY := V[1];
  LocalCaps.MaxWorkGroupCountZ := V[2];
  for I := 0 to 2 do
    glGetIntegeri_v(GL_MAX_COMPUTE_WORK_GROUP_SIZE, Cardinal(I), @V[I]);
  LocalCaps.MaxWorkGroupSizeX := V[0];
  LocalCaps.MaxWorkGroupSizeY := V[1];
  LocalCaps.MaxWorkGroupSizeZ := V[2];
  glGetIntegerv(GL_MAX_COMPUTE_WORK_GROUP_INVOCATIONS, @I);
  LocalCaps.MaxWorkGroupInvocations := I;
  glGetIntegerv(GL_MAX_IMAGE_UNITS, @I);
  LocalCaps.MaxImageUnits := I;
  { GL_MAX_SHADER_STORAGE_BLOCK_SIZE is >= 2GB on 64-bit drivers and
    reported as a possibly-clamped 32-bit query result. }
glGetIntegerv(GL_MAX_SHADER_STORAGE_BLOCK_SIZE, @I);
LocalCaps.MaxSSBOSize := Int64(Cardinal(I));
  LocalCaps.BackendName := 'OpenGL';
  LocalCaps.ComputeSupport := True;

  SetRaylibComputeCaps(LocalCaps);
  SetRaylibComputeShaderFactory(RCOpenGLCreateShader);
  SetRaylibComputeBufferFactory(RCOpenGLCreateBuffer);
  Result := True;
end;

function RCOpenGLCreateShader: TComputeShaderBase;
begin
  Result := TRaylibComputeShader.Create;
end;

function RCOpenGLCreateBuffer: TComputeBufferBase;
begin
  Result := TRCBufferOpenGL.Create;
end;

procedure RCOpenGLBackendShutdown;
begin
  { Entry points stay cached: they are process-wide driver exports and the
    context itself belongs to Raylib. Nothing to release here. }
end;

{ -------------------------------------------------------------------------- }
{ TRaylibComputeShader                                                       }
{ -------------------------------------------------------------------------- }

constructor TRaylibComputeShader.Create;
begin
  inherited Create;
  FProgram := 0;
  FUniformCache := TDictionary<string, Integer>.Create;
end;

destructor TRaylibComputeShader.Destroy;
begin
  ReleaseProgram;
  FreeAndNil(FUniformCache);
  inherited;
end;

procedure TRaylibComputeShader.ReleaseProgram;
begin
  if (FProgram <> 0) and GLEntriesLoaded and (wglGetCurrentContext <> 0) then
    glDeleteProgram(FProgram);
  FProgram := 0;
end;

function TRaylibComputeShader.CompileAndLink(const ASource: UTF8String;
  out AError: string): Boolean;
var
  Shader: Cardinal;
  SrcPtr: PAnsiChar;
  SrcLen: Integer;
  Status: Integer;
  LogLen: Integer;
  LogBufA: RawByteString;
begin
  Result := False;
  AError := '';
  if not GLEntriesLoaded then
  begin
    AError := 'OpenGL compute entry points are not loaded.';
    Exit;
  end;

  Shader := glCreateShader(GL_COMPUTE_SHADER);
  if Shader = 0 then
  begin
    AError := 'glCreateShader(GL_COMPUTE_SHADER) returned 0.';
    Exit;
  end;
  try
    SrcPtr := PAnsiChar(ASource);
    SrcLen := Length(ASource);
    glShaderSource(Shader, 1, @SrcPtr, @SrcLen);
    glCompileShader(Shader);

    glGetShaderiv(Shader, GL_COMPILE_STATUS, @Status);
    if Status = GL_FALSE then
    begin
      glGetShaderiv(Shader, GL_INFO_LOG_LENGTH, @LogLen);
      if LogLen > 0 then
      begin
        SetLength(LogBufA, LogLen);
        FillChar(Pointer(LogBufA)^, LogLen, 0);
        glGetShaderInfoLog(Shader, LogLen, nil, PAnsiChar(LogBufA));
        AError := 'Compute shader compile failed: ' + string(PAnsiChar(LogBufA));
      end
      else
        AError := 'Compute shader compile failed (no info log).';
      Exit;
    end;

    FProgram := glCreateProgram();
    if FProgram = 0 then
    begin
      AError := 'glCreateProgram() returned 0.';
      Exit;
    end;
    glAttachShader(FProgram, Shader);
    glLinkProgram(FProgram);

    glGetProgramiv(FProgram, GL_LINK_STATUS, @Status);
    if Status = GL_FALSE then
    begin
      glGetProgramiv(FProgram, GL_INFO_LOG_LENGTH, @LogLen);
      if LogLen > 0 then
      begin
        SetLength(LogBufA, LogLen);
        FillChar(Pointer(LogBufA)^, LogLen, 0);
        glGetProgramInfoLog(FProgram, LogLen, nil, PAnsiChar(LogBufA));
        AError := 'Compute program link failed: ' + string(PAnsiChar(LogBufA));
      end
      else
        AError := 'Compute program link failed (no info log).';
      glDeleteProgram(FProgram);
      FProgram := 0;
      Exit;
    end;
    Result := True;
  finally
    { The shader object can be detached and deleted once the program is
      linked (GL keeps its own reference for the linked program). }
    glDeleteShader(Shader);
  end;
end;

function TRaylibComputeShader.LoadFromSource(const AGlslSource: string): Boolean;
var
  Err: string;
begin
  ReleaseProgram;
  FUniformCache.Clear;
  Result := CompileAndLink(UTF8String(AGlslSource), Err);
  FLastError := Err;
end;

function TRaylibComputeShader.LoadFromFile(const AFileName: string): Boolean;
var
  Src: TStringList;
  Err: string;
begin
  if not FileExists(PAnsiChar(AFileName)) then
  begin
    FLastError := 'Compute shader file not found: ' + AFileName;
    Exit(False);
  end;
  Src := TStringList.Create;
  try
    Src.LoadFromFile(AFileName, TEncoding.UTF8);
    ReleaseProgram;
    FUniformCache.Clear;
    Result := CompileAndLink(UTF8String(Src.Text), Err);
    FLastError := Err;
  finally
    Src.Free;
  end;
end;

function TRaylibComputeShader.GetUniformLocation(const AName: string): Integer;
var
  NameA: RawByteString;
  Loc: Integer;
begin
  { Cached lookup: -1 results (uniform not present or optimized out) are
    cached too, so repeated calls never hit the driver again. }
  if FUniformCache.TryGetValue(AName, Result) then
    Exit;
  if FProgram = 0 then
    Exit(-1);
  NameA := UTF8String(AName);
  Loc := glGetUniformLocation(FProgram, PAnsiChar(NameA));
  FUniformCache.Add(AName, Loc);
  Result := Loc;
end;

procedure TRaylibComputeShader.Bind;
begin
  if FProgram = 0 then
    raise ERaylibCompute.Create('TRaylibComputeShader.Bind: no compiled program. Call LoadFromSource first.');
  { Flush Raylib's batch so pending draw calls complete before the compute
    program replaces the current shader, and re-sync rlgl's default shader
    bookkeeping exactly as Yutani.Render.Gras.pas does around dispatches;
    then bind the compute program. }
  rlDrawRenderBatchActive();
  rlSetShader(rlGetShaderIdDefault(), rlGetShaderLocsDefault());
  glUseProgram(FProgram);
end;

procedure TRaylibComputeShader.Unbind;
begin
  glUseProgram(0);
  { Restore rlgl's default shader so Raylib's next DrawTexture / DrawFPS
    starts from the state it expects; flush so the swap happens cleanly. }
  rlSetShader(rlGetShaderIdDefault(), rlGetShaderLocsDefault());
  rlDrawRenderBatchActive();
end;

function TRaylibComputeShader.SetInt(const AName: string; AValue: Integer): Boolean;
var
  Loc: Integer;
begin
  Loc := GetUniformLocation(AName);
  Result := Loc >= 0;
  if Result then
    glUniform1i(Loc, AValue);
end;

function TRaylibComputeShader.SetFloat(const AName: string; AValue: Single): Boolean;
var
  Loc: Integer;
begin
  Loc := GetUniformLocation(AName);
  Result := Loc >= 0;
  if Result then
    glUniform1f(Loc, AValue);
end;

function TRaylibComputeShader.SetVec2(const AName: string; AX, AY: Single): Boolean;
var
  Loc: Integer;
begin
  Loc := GetUniformLocation(AName);
  Result := Loc >= 0;
  if Result then
    glUniform2f(Loc, AX, AY);
end;

function TRaylibComputeShader.SetVec3(const AName: string; AX, AY, AZ: Single): Boolean;
var
  Loc: Integer;
begin
  Loc := GetUniformLocation(AName);
  Result := Loc >= 0;
  if Result then
    glUniform3f(Loc, AX, AY, AZ);
end;

function TRaylibComputeShader.SetVec4(const AName: string; AX, AY, AZ, AW: Single): Boolean;
var
  Loc: Integer;
begin
  Loc := GetUniformLocation(AName);
  Result := Loc >= 0;
  if Result then
    glUniform4f(Loc, AX, AY, AZ, AW);
end;

function TRaylibComputeShader.SetMat4(const AName: string;
  const AValue: array of Single): Boolean;
var
  Loc: Integer;
begin
  if Length(AValue) < 16 then
    Exit(False);
  Loc := GetUniformLocation(AName);
  Result := Loc >= 0;
  if Result then
    glUniformMatrix4fv(Loc, 1, GL_FALSE, @AValue[0]);
end;

function TRaylibComputeShader.BindImageTexture(AUnit: Cardinal; ATextureId: Cardinal;
  AFormat: Cardinal; AAccess: Cardinal): Boolean;
begin
  if not GLEntriesLoaded then
    Exit(False);
  { level 0, not layered, layer 0: a Raylib TTexture2D is a plain 2D
    image, so any TTexture2D.id can be written directly as image2D. }
  glBindImageTexture(AUnit, ATextureId, 0, GL_FALSE, 0, AAccess, AFormat);
  Result := glGetError() = GL_NO_ERROR;
end;

function TRaylibComputeShader.BindImageTextureRC(AUnit: Cardinal; ATextureId: Cardinal;
  AFormat: TRCImageFormat; AAccess: TRCImageAccess): Boolean;
begin
  Result := BindImageTexture(AUnit, ATextureId,
    RCImageFormatToGL(AFormat), RCImageAccessToGL(AAccess));
end;

procedure TRaylibComputeShader.Dispatch(AGroupsX: Cardinal; AGroupsY: Cardinal; AGroupsZ: Cardinal);
begin
  if FProgram = 0 then
    raise ERaylibCompute.Create('TRaylibComputeShader.Dispatch: no compiled program.');
  if not GLEntriesLoaded then
    raise ERaylibCompute.Create('OpenGL compute entry points are not loaded.');
  glDispatchCompute(AGroupsX, AGroupsY, AGroupsZ);
end;

procedure TRaylibComputeShader.MemoryBarrier(ABarriers: Cardinal);
begin
  if not GLEntriesLoaded then
    Exit;
  glMemoryBarrier(ABarriers);
end;

{ -------------------------------------------------------------------------- }
{ TRCBufferOpenGL                                                            }
{ -------------------------------------------------------------------------- }

constructor TRCBufferOpenGL.Create;
begin
  inherited Create;
  FBufferId := 0;
end;

destructor TRCBufferOpenGL.Destroy;
begin
  if (FBufferId <> 0) and GLEntriesLoaded and (wglGetCurrentContext <> 0) then
    glDeleteBuffers(1, @FBufferId);
  FBufferId := 0;
  inherited;
end;

procedure TRCBufferOpenGL.Allocate(ACount: Integer; AUsage: Cardinal);
begin
  if not GLEntriesLoaded then
    raise ERaylibCompute.Create('OpenGL compute entry points are not loaded.');
  if ACount < 1 then
    raise ERaylibCompute.Create('TComputeBufferBase.Allocate requires a positive record count.');
  if FBufferId <> 0 then
    glDeleteBuffers(1, @FBufferId);
  FCount := ACount;
  FUsage := AUsage;
  glGenBuffers(1, @FBufferId);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBufferId);
  { Null data allocation reserves the VRAM without an upload. }
  glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt(ACount) * FItemSize, nil, AUsage);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;

procedure TRCBufferOpenGL.Bind(ABindingIndex: Cardinal);
begin
  if FBufferId = 0 then
    raise ERaylibCompute.Create('TRCBufferOpenGL is not allocated.');
  glBindBufferBase(GL_SHADER_STORAGE_BUFFER, ABindingIndex, FBufferId);
end;

procedure TRCBufferOpenGL.Upload(const AData);
begin
  if FBufferId = 0 then
    raise ERaylibCompute.Create('TRCBufferOpenGL is not allocated.');
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBufferId);
  glBufferData(GL_SHADER_STORAGE_BUFFER, NativeInt(FCount) * FItemSize, @AData,
    FUsage);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;

procedure TRCBufferOpenGL.UploadSlice(AStartIndex, ACount: Integer; const AData);
begin
  if FBufferId = 0 then
    raise ERaylibCompute.Create('TRCBufferOpenGL is not allocated.');
  if (AStartIndex < 0) or (AStartIndex + ACount > FCount) then
    raise ERaylibCompute.Create('TRCBufferOpenGL.UploadSlice: range exceeds allocation.');
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBufferId);
  glBufferSubData(GL_SHADER_STORAGE_BUFFER, NativeInt(AStartIndex) * FItemSize,
    NativeInt(ACount) * FItemSize, @AData);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;

procedure TRCBufferOpenGL.Download(AStartIndex, ACount: Integer; out AData);
begin
  if FBufferId = 0 then
    raise ERaylibCompute.Create('TRCBufferOpenGL is not allocated.');
  if (AStartIndex < 0) or (AStartIndex + ACount > FCount) then
    raise ERaylibCompute.Create('TRCBufferOpenGL.Download: range exceeds allocation.');
  { Make compute writes visible to the CPU read below (the spec requires a
    buffer-update barrier before glGetBufferSubData reads SSBO data). }
  if GLEntriesLoaded then
    glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBufferId);
  glGetBufferSubData(GL_SHADER_STORAGE_BUFFER, NativeInt(AStartIndex) * FItemSize,
    NativeInt(ACount) * FItemSize, @AData);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;

function TRCBufferOpenGL.MapWrite: Pointer;
begin
  if FBufferId = 0 then
    raise ERaylibCompute.Create('TRCBufferOpenGL is not allocated.');
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBufferId);
  Result := glMapBufferRange(GL_SHADER_STORAGE_BUFFER, 0,
    NativeInt(FCount) * FItemSize,
    GL_MAP_WRITE_BIT or GL_MAP_INVALIDATE_BUFFER_BIT);
  { The binding stays held so the mapping stays alive; Unmap releases it.
    glUnmapBuffer implicitly publishes the CPU writes to the GPU. }
end;

procedure TRCBufferOpenGL.Unmap;
begin
  if FBufferId = 0 then
    Exit;
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, FBufferId);
  glUnmapBuffer(GL_SHADER_STORAGE_BUFFER);
  glBindBuffer(GL_SHADER_STORAGE_BUFFER, 0);
end;

{ -------------------------------------------------------------------------- }
{ Unit initialization: register the OpenGL backend with the base factory.    }
{ -------------------------------------------------------------------------- }

initialization
  RegisterRaylibComputeBackend('OpenGL',
    RCOpenGLBackendSupported, RCOpenGLBackendInit, RCOpenGLBackendShutdown);

end.
