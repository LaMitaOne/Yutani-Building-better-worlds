unit Yutani.Raylib.ComputeShaderBase;

{*******************************************************************************
  RaylibCompute4Delphi - platform-agnostic core. v1.0

  Defines the backend-neutral compute shader API shared by all backend units:
  Yutani.Raylib.ComputeShaderBase.OpenGL.pas (Windows OpenGL 4.3) today,
  *.GLES / *.Metal / *.Vulkan.pas units plug in later without changing any
  application code. Contains:

    - backend-agnostic enums (buffer usage, memory barriers, image
      access/format) plus their conversions to GL 4.3 numeric values,
    - the GL-aligned numeric constants used by the public API defaults
      (identical on every backend; non-GL backends translate them
      internally),
    - abstract base classes TComputeShaderBase / TComputeBufferBase,
    - the generic typed SSBO wrapper TRaylibSSBO<T>,
    - the backend registration / factory / hardware caps layer.

  Usage:
    1. Create the Raylib window first (InitWindow) so the graphics context
       exists.
    2. Call InitRaylibCompute - it picks and initializes the platform
       backend (OpenGL on MSWINDOWS).
    3. Create TRaylibComputeShader / TRaylibSSBO<T> objects and use them
       through the identical public API on every backend.

  Backend registration: a backend unit calls RegisterRaylibComputeBackend
  from its initialization section; InitRaylibCompute then instantiates the
  last registered backend that declares itself supported.
*******************************************************************************}

interface

uses
  System.SysUtils;

const
  { Public GL-aligned constants used as default parameter values of the
    backend-neutral API. All backends accept these numeric values (GLES
    uses the same numbers; Metal/Vulkan backends translate them). }

  { Buffer usage tokens (glBufferData usage argument). }
  GL_STREAM_DRAW  = $88E0;
  GL_STREAM_READ  = $88E1;
  GL_STREAM_COPY  = $88E2;
  GL_STATIC_DRAW  = $88E4;
  GL_STATIC_READ  = $88E5;
  GL_STATIC_COPY  = $88E6;
  GL_DYNAMIC_DRAW = $88E8;
  GL_DYNAMIC_READ = $88E9;
  GL_DYNAMIC_COPY = $88EA;

  { Memory barrier bits (glMemoryBarrier argument). }
  GL_VERTEX_ATTRIB_ARRAY_BARRIER_BIT  = $00000001;
  GL_ELEMENT_ARRAY_BARRIER_BIT        = $00000002;
  GL_UNIFORM_BARRIER_BIT              = $00000004;
  GL_TEXTURE_FETCH_BARRIER_BIT        = $00000008;
  GL_SHADER_IMAGE_ACCESS_BARRIER_BIT  = $00000020;
  GL_COMMAND_BARRIER_BIT              = $00000040;
  GL_TEXTURE_UPDATE_BARRIER_BIT       = $00000100;
  GL_BUFFER_UPDATE_BARRIER_BIT       = $00000200;
  GL_FRAMEBUFFER_BARRIER_BIT          = $00000400;
  GL_SHADER_STORAGE_BARRIER_BIT       = $00002000;
  GL_CLIENT_MAPPED_BUFFER_BARRIER_BIT = $00004000;
  GL_QUERY_BUFFER_BARRIER_BIT         = $00008000;
  GL_ALL_BARRIER_BITS                 = Cardinal($FFFFFFFF);

  { Shader image access modes (glBindImageTexture access argument). }
  GL_READ_ONLY  = $88B8;
  GL_WRITE_ONLY = $88B9;
  GL_READ_WRITE = $88BA;

  { Image formats for glBindImageTexture (subset used with Raylib
    textures). }
  GL_RGBA8      = $8058;
  GL_RGBA32F    = $8814;
  GL_RGBA16F    = $881A;
  GL_RG32F      = $8230;
  GL_R32UI      = $8236;
  GL_R8         = $8229;
  GL_RGBA8UI    = $8D7C;
  GL_RGBA8I     = $8D8E;

type
  { Exceptions raised by the Raylib compute layer. }
  ERaylibCompute = class(Exception);

  { Buffer usage hints, aligned 1:1 with the GL usage tokens above; the
    enum is the friendly spelling, RCBufUsageToGL yields the token. }
  TRCBufUsage = (
    rcbuStreamDraw,   // Written once, read rarely
    rcbuStreamRead,    // Computed once, read back repeatedly
    rcbuStreamCopy,   // Computed once, used for further GPU work
    rcbuStaticDraw,   // Set once, read many times
    rcbuStaticRead,   // Computed once, read back many times
    rcbuStaticCopy,  // Computed once, used as GPU source many times
    rcbuDynamicDraw,  // Modified repeatedly, used many times (SSBO default)
    rcbuDynamicRead,  // Modified repeatedly, read back
    rcbuDynamicCopy   // GPU read/write across dispatches (ping-pong)
  );

  { Memory barrier scope as a friendly set; RCBarriersToBits yields the
    numeric mask accepted by TComputeShaderBase.MemoryBarrier. }
  TRCBarrier = (
    rcbVertexAttribArray,  // Vertex attrib data written by compute
    rcbElementArray,       // Index data written by compute
    rcbUniform,            // Uniform buffer writes must be visible
    rcbTextureFetch,       // Texture data written by compute
    rcbShaderImageAccess,  // image2D writes must be visible
    rcbCommand,            // Indirect command data written by compute
    rcbTextureUpdate,      // Texture uploads visible to the GPU itself
    rcbBufferUpdate,       // Buffer writes visible to readback APIs
    rcbFramebuffer,        // Framebuffer writes visible to CPU reads
    rcbClientMappedBuffers,// Persistent-mapped ranges flushed to GPU
    rcbShaderStorage,      // SSBO writes must be visible
    rcbQueryBuffer,        // Query results written by compute
    rcbAll                 // Conservatively sync everything
  );
  TRCBarriers = set of TRCBarrier;

  { Shader image access modes for BindImageTexture. }
  TRCImageAccess = (
    rciaReadOnly,
    rciaWriteOnly,
    rciaReadWrite
  );

  { Internal image formats for image2D binding; ordinals equal the GL
    enum values. Only the common subset used with Raylib textures. }
  TRCImageFormat = (
    rcifRGBA8   = $8058,
    rcifRGBA8UI = $8D7C,
    rcifRGBA8I  = $8D8E,
    rcifRGBA16F = $881A,
    rcifRGBA32F = $8814,
    rcifRG32F   = $8230,
    rcifR32UI   = $8236,
    rcifR8      = $8229
  );

  { Function prototypes used by backend registration. A backend reports
    whether it can run on this machine, initializes itself on the active
    Raylib context and optionally releases its resources on shutdown. }
  TRCBackendSupportedFunc = function: Boolean;
  TRCBackendInitFunc = function: Boolean;
  TRCBackendShutdownFunc = procedure;

  { Hardware limits reported by the active backend after InitRaylibCompute. }
  TRCComputeCaps = record
    MaxWorkGroupCountX: Integer;       // Max dispatch groups, X axis
    MaxWorkGroupCountY: Integer;
    MaxWorkGroupCountZ: Integer;
    MaxWorkGroupSizeX: Integer;        // Max local_size, X axis
    MaxWorkGroupSizeY: Integer;
    MaxWorkGroupSizeZ: Integer;
    MaxWorkGroupInvocations: Integer;  // Max total invocations per group
    MaxSSBOSize: Int64;                 // Max shader storage buffer bytes
    MaxImageUnits: Integer;            // Max bindable image2D units
    BackendName: string;                // e.g. 'OpenGL'
    ComputeSupport: Boolean;            // True after successful init
  end;

  { Abstract buffer base; concrete backends implement the actual GPU
    resource. AUsage parameters take the GL usage tokens declared above;
    RCBufUsageToGL converts the friendly enum when preferred. }
  TComputeBufferBase = class abstract(TObject)
  protected
    FUsage: Cardinal;   // GL usage token chosen at Allocate time
    FCount: Integer;    // Number of T-sized records allocated
    FItemSize: Integer; // SizeOf(T) in bytes
  public
    { Allocates storage for ACount records of FItemSize bytes each. }
    procedure Allocate(ACount: Integer; AUsage: Cardinal); virtual; abstract;

    { Binds the buffer to the given SSBO binding point for compute access. }
    procedure Bind(ABindingIndex: Cardinal); virtual; abstract;

    { Uploads Count records starting at AData into the whole buffer. }
    procedure Upload(const AData); virtual; abstract;

    { Uploads ACount records starting at AData into buffer record
      AStartIndex. }
    procedure UploadSlice(AStartIndex, ACount: Integer; const AData); virtual; abstract;

    { Downloads ACount records starting at buffer record AStartIndex into
      AData. }
    procedure Download(AStartIndex, ACount: Integer; out AData); virtual; abstract;

    { Maps the whole buffer for CPU write access (invalidate + write). }
    function MapWrite: Pointer; virtual; abstract;

    { Unmaps a previously mapped buffer. }
    procedure Unmap; virtual; abstract;

    property Count: Integer read FCount;
    property ItemSize: Integer read FItemSize;
    property Usage: Cardinal read FUsage;
  end;

  { Abstract compute shader base; concrete backends implement program
    compilation, cached uniforms, dispatch and image binding. AFormat and
    AAccess take the GL numeric values declared above; RCImageFormatToGL /
    RCImageAccessToGL convert the friendly enums when preferred. }
  TComputeShaderBase = class abstract(TObject)
  protected
    FLastError: string;
  public
    { Compiles a compute shader from GLSL source text. Returns True on
      success; on failure LastError holds the driver info log. }
    function LoadFromSource(const ASource: string): Boolean; virtual; abstract;

    { Compiles a compute shader from a UTF-8 source file. }
    function LoadFromFile(const AFileName: string): Boolean; virtual; abstract;

    { Activates the program for uniform setup and dispatch. Implementations
      must flush and preserve the host renderer's batch state (rlgl). }
    procedure Bind; virtual; abstract;

    { Deactivates the program and restores the host renderer's state. }
    procedure Unbind; virtual; abstract;

    { Cached uniform setters: the location is looked up once per name and
      remembered; unknown names return False and change nothing. }
    function SetInt(const AName: string; AValue: Integer): Boolean; virtual; abstract;
    function SetFloat(const AName: string; AValue: Single): Boolean; virtual; abstract;
    function SetVec2(const AName: string; AX, AY: Single): Boolean; virtual; abstract;
    function SetVec3(const AName: string; AX, AY, AZ: Single): Boolean; virtual; abstract;
    function SetVec4(const AName: string; AX, AY, AZ, AW: Single): Boolean; virtual; abstract;
    function SetMat4(const AName: string; const AValue: array of Single): Boolean; virtual; abstract;

    { Binds a texture id (e.g. Raylib TTexture2D.id) as a shader-writable
      image2D at the given image unit. Returns True on success. }
    function BindImageTexture(AUnit: Cardinal; ATextureId: Cardinal;
      AFormat: Cardinal = GL_RGBA8;
      AAccess: Cardinal = GL_WRITE_ONLY): Boolean; virtual; abstract;

    { Launches AGroupsX * AGroupsY * AGroupsZ work groups. }
    procedure Dispatch(AGroupsX: Cardinal; AGroupsY: Cardinal = 1;
      AGroupsZ: Cardinal = 1); virtual; abstract;

    { Places a memory barrier so subsequent reads see compute writes. }
    procedure MemoryBarrier(ABarriers: Cardinal = GL_SHADER_STORAGE_BARRIER_BIT or
      GL_SHADER_IMAGE_ACCESS_BARRIER_BIT); virtual; abstract;

    property LastError: string read FLastError;
  end;

  { Factory function for buffers; the active backend publishes its own
    through SetRaylibComputeBufferFactory. }
  TRCBufferFactoryFunc = function: TComputeBufferBase;
  { Factory function for shaders. }
  TRCShaderFactoryFunc = function: TComputeShaderBase;

  { Generic SSBO wrapper: one strongly-typed record layout on top of a
    backend buffer. T must be a plain record without managed fields
    because the buffer is raw GPU memory (std430-style flat layout). }
  TRaylibSSBO<T: record> = class(TObject)
  private
    FBuffer: TComputeBufferBase;
    FCount: Integer;
    function GetItemSize: Integer;
  public
    { Creates the SSBO with storage for ACount records of T on the active
      backend. AUsage defaults to GL_DYNAMIC_DRAW; use GL_DYNAMIC_COPY for
      GPU-resident ping-pong buffers. }
    constructor Create(ACount: Integer; AUsage: Cardinal = GL_DYNAMIC_DRAW);
    destructor Destroy; override;

    { Binds the buffer to SSBO binding index ABindingIndex. }
    procedure Bind(ABindingIndex: Cardinal);

    { Uploads a full array of T; length must not exceed the allocated
      count. }
    procedure Upload(const AData: TArray<T>);

    { Uploads ACount records from AData (the slice itself) into the buffer
      starting at record index AStartIndex. }
    procedure UploadSlice(AStartIndex, ACount: Integer; const AData: TArray<T>);

    { Downloads the whole buffer into AData (resized automatically). }
    procedure Download(var AData: TArray<T>);

    { Maps the whole buffer for CPU writes; the returned pointer is valid
      only until Unmap is called. }
    function MapWrite: Pointer;
    procedure Unmap;

    { Raw backend buffer for advanced use (direct GL, extra barriers). }
    property Buffer: TComputeBufferBase read FBuffer;
    property Count: Integer read FCount;
    property ItemSize: Integer read GetItemSize;
  end;

{ Backend registration. Backend units call this from their initialization
  section. When several backends can run, the one registered LAST wins:
  register generic backends first, specialized ones last. }
procedure RegisterRaylibComputeBackend(const AName: string;
  ASupported: TRCBackendSupportedFunc; AInit: TRCBackendInitFunc;
  AShutdown: TRCBackendShutdownFunc);

{ Set the shader factory of the active backend (backends call this from
  their Init function). }
procedure SetRaylibComputeShaderFactory(AFactory: TRCShaderFactoryFunc);

{ Set the buffer factory of the active backend (backends call this from
  their Init function). }
procedure SetRaylibComputeBufferFactory(AFactory: TRCBufferFactoryFunc);

{ Set the reported hardware caps (backends call this from their Init). }
procedure SetRaylibComputeCaps(const ACaps: TRCComputeCaps);

{ Initializes the best available backend on the already-created Raylib
  context. Returns True when a backend initialized successfully. Safe to
  call repeatedly; once a backend is active further calls are no-ops that
  return True. Call only AFTER InitWindow (the backend hooks the active
  context) and BEFORE creating shaders/buffers. }
function InitRaylibCompute: Boolean;

{ Releases the active backend. Call before CloseWindow. }
procedure ShutdownRaylibCompute;

{ Hardware limits of the active backend (zeroed before initialization):
  MaxWorkGroupCount* (dispatch groups per axis), MaxWorkGroupSize*
  (local_size per axis), MaxWorkGroupInvocations, MaxSSBOSize,
  MaxImageUnits. }
function RaylibComputeCaps: TRCComputeCaps;

{ True after InitRaylibCompute succeeded. }
function RaylibComputeReady: Boolean;

{ Creates a shader of the active backend (raises when not initialized). }
function CreateRaylibComputeShader: TComputeShaderBase;

{ Creates a buffer of the active backend (raises when not initialized). }
function CreateRaylibComputeBuffer: TComputeBufferBase;

{ Converts the friendly barrier set to the numeric GL mask. }
function RCBarriersToBits(ABarriers: TRCBarriers): Cardinal;

{ Converts the friendly buffer usage enum to the GL usage token. }
function RCBufUsageToGL(AUsage: TRCBufUsage): Cardinal;

{ Converts the friendly image format enum to the GL format value. }
function RCImageFormatToGL(AFormat: TRCImageFormat): Cardinal;

{ Converts the friendly image access enum to the GL access value. }
function RCImageAccessToGL(AAccess: TRCImageAccess): Cardinal;

implementation

type
  TRCBackendInfo = record
    Name: string;
    Supported: TRCBackendSupportedFunc;
    Init: TRCBackendInitFunc;
    Shutdown: TRCBackendShutdownFunc;
  end;

var
  Backends: array of TRCBackendInfo;
  ActiveBackend: TRCBackendInfo;
  BackendActive: Boolean = False;
  Caps: TRCComputeCaps;
  ShaderFactory: TRCShaderFactoryFunc;
  BufferFactory: TRCBufferFactoryFunc;

procedure RegisterRaylibComputeBackend(const AName: string;
  ASupported: TRCBackendSupportedFunc; AInit: TRCBackendInitFunc;
  AShutdown: TRCBackendShutdownFunc);
var
  N: Integer;
begin
  { Replace an existing registration of the same name so re-registration
    never duplicates entries. }
  for N := 0 to High(Backends) do
    if SameText(Backends[N].Name, AName) then
    begin
      Backends[N].Supported := ASupported;
      Backends[N].Init := AInit;
      Backends[N].Shutdown := AShutdown;
      Exit;
    end;
  N := Length(Backends);
  SetLength(Backends, N + 1);
  Backends[N].Name := AName;
  Backends[N].Supported := ASupported;
  Backends[N].Init := AInit;
  Backends[N].Shutdown := AShutdown;
end;

procedure SetRaylibComputeShaderFactory(AFactory: TRCShaderFactoryFunc);
begin
  ShaderFactory := AFactory;
end;

procedure SetRaylibComputeBufferFactory(AFactory: TRCBufferFactoryFunc);
begin
  BufferFactory := AFactory;
end;

procedure SetRaylibComputeCaps(const ACaps: TRCComputeCaps);
begin
  Caps := ACaps;
end;

function InitRaylibCompute: Boolean;
var
  I: Integer;
  Idx: Integer;
begin
  Result := False;
  if BackendActive then
    Exit(True);

  Caps := Default(TRCComputeCaps);

  { Pick the last registered backend that declares itself supported. }
  Idx := -1;
  for I := 0 to High(Backends) do
    if Assigned(Backends[I].Supported) and Backends[I].Supported() then
      Idx := I;
  if Idx < 0 then
    Exit(False);

  if not Backends[Idx].Init() then
    Exit(False);

  ActiveBackend := Backends[Idx];
  BackendActive := True;
  { The backend published caps through SetRaylibComputeCaps during Init;
    make sure the identity fields are filled regardless. }
  if Caps.BackendName = '' then
    Caps.BackendName := Backends[Idx].Name;
  Caps.ComputeSupport := True;
  Result := True;
end;

procedure ShutdownRaylibCompute;
begin
  if not BackendActive then
    Exit;
  if Assigned(ActiveBackend.Shutdown) then
    ActiveBackend.Shutdown();
  BackendActive := False;
  ShaderFactory := nil;
  BufferFactory := nil;
  Caps := Default(TRCComputeCaps);
end;

function RaylibComputeCaps: TRCComputeCaps;
begin
  Result := Caps;
end;

function RaylibComputeReady: Boolean;
begin
  Result := BackendActive;
end;

function CreateRaylibComputeShader: TComputeShaderBase;
begin
  if (not BackendActive) or (ShaderFactory = nil) then
    raise ERaylibCompute.Create('Raylib compute backend is not initialized. Call InitRaylibCompute after InitWindow.');
  Result := ShaderFactory();
end;

function CreateRaylibComputeBuffer: TComputeBufferBase;
begin
  if (not BackendActive) or (BufferFactory = nil) then
    raise ERaylibCompute.Create('Raylib compute backend is not initialized. Call InitRaylibCompute after InitWindow.');
  Result := BufferFactory();
end;

function RCBarriersToBits(ABarriers: TRCBarriers): Cardinal;
begin
  Result := 0;
  if rcbVertexAttribArray in ABarriers then Result := Result or $00000001;
  if rcbElementArray in ABarriers then Result := Result or $00000002;
  if rcbUniform in ABarriers then Result := Result or $00000004;
  if rcbTextureFetch in ABarriers then Result := Result or $00000008;
  if rcbShaderImageAccess in ABarriers then Result := Result or $00000020;
  if rcbCommand in ABarriers then Result := Result or $00000040;
  if rcbTextureUpdate in ABarriers then Result := Result or $00000100;
  if rcbBufferUpdate in ABarriers then Result := Result or $00000200;
  if rcbFramebuffer in ABarriers then Result := Result or $00000400;
  if rcbClientMappedBuffers in ABarriers then Result := Result or $00004000;
  if rcbShaderStorage in ABarriers then Result := Result or $00002000;
  if rcbQueryBuffer in ABarriers then Result := Result or $00008000;
  if rcbAll in ABarriers then Result := $FFFFFFFF;
end;

function RCBufUsageToGL(AUsage: TRCBufUsage): Cardinal;
begin
  case AUsage of
    rcbuStreamDraw:  Result := GL_STREAM_DRAW;
    rcbuStreamRead:  Result := GL_STREAM_READ;
    rcbuStreamCopy:  Result := GL_STREAM_COPY;
    rcbuStaticDraw:  Result := GL_STATIC_DRAW;
    rcbuStaticRead:  Result := GL_STATIC_READ;
    rcbuStaticCopy:  Result := GL_STATIC_COPY;
    rcbuDynamicDraw: Result := GL_DYNAMIC_DRAW;
    rcbuDynamicRead: Result := GL_DYNAMIC_READ;
    rcbuDynamicCopy: Result := GL_DYNAMIC_COPY;
  else
    Result := GL_DYNAMIC_DRAW;
  end;
end;

function RCImageFormatToGL(AFormat: TRCImageFormat): Cardinal;
begin
  Result := Cardinal(AFormat); // enum ordinals are the GL values already
end;

function RCImageAccessToGL(AAccess: TRCImageAccess): Cardinal;
begin
  case AAccess of
    rciaReadOnly:  Result := GL_READ_ONLY;
    rciaWriteOnly: Result := GL_WRITE_ONLY;
    rciaReadWrite: Result := GL_READ_WRITE;
  else
    Result := GL_WRITE_ONLY;
  end;
end;

{ TRaylibSSBO<T> }

constructor TRaylibSSBO<T>.Create(ACount: Integer; AUsage: Cardinal);
begin
  inherited Create;
  if ACount < 1 then
    raise ERaylibCompute.Create('TRaylibSSBO requires a positive record count.');
  FBuffer := CreateRaylibComputeBuffer();
  FBuffer.FItemSize := SizeOf(T);
  FBuffer.Allocate(ACount, AUsage);
  FCount := FBuffer.Count;
end;

destructor TRaylibSSBO<T>.Destroy;
begin
  FreeAndNil(FBuffer);
  inherited;
end;

function TRaylibSSBO<T>.GetItemSize: Integer;
begin
  if FBuffer <> nil then
    Result := FBuffer.ItemSize
  else
    Result := SizeOf(T);
end;


procedure TRaylibSSBO<T>.Bind(ABindingIndex: Cardinal);
begin
  if FBuffer = nil then
    raise ERaylibCompute.Create('TRaylibSSBO is not allocated.');
  FBuffer.Bind(ABindingIndex);
end;

procedure TRaylibSSBO<T>.Upload(const AData: TArray<T>);
begin
  if Length(AData) = 0 then
    raise ERaylibCompute.Create('TRaylibSSBO.Upload requires a non-empty array.');
  if Length(AData) > FCount then
    raise ERaylibCompute.CreateFmt('TRaylibSSBO.Upload: %d records exceed the allocated %d.', [Length(AData), FCount]);

  if Length(AData) = FCount then
    FBuffer.Upload(AData[0])
  else
    FBuffer.UploadSlice(0, Length(AData), AData[0]);
end;

procedure TRaylibSSBO<T>.UploadSlice(AStartIndex, ACount: Integer; const AData: TArray<T>);
begin
  if (ACount < 1) or (Length(AData) < ACount) then
    raise ERaylibCompute.Create('TRaylibSSBO.UploadSlice: slice count exceeds the supplied array.');
  if (AStartIndex < 0) or (AStartIndex + ACount > FCount) then
    raise ERaylibCompute.CreateFmt('TRaylibSSBO.UploadSlice: range %d..%d exceeds the allocated %d records.', [AStartIndex, AStartIndex + ACount - 1, FCount]);
  FBuffer.UploadSlice(AStartIndex, ACount, AData[0]);
end;

procedure TRaylibSSBO<T>.Download(var AData: TArray<T>);
begin
  if (FBuffer = nil) or (FCount = 0) then
    raise ERaylibCompute.Create('TRaylibSSBO.Download requires an allocated buffer.');
  SetLength(AData, FCount);
  FBuffer.Download(0, FCount, AData[0]);
end;

function TRaylibSSBO<T>.MapWrite: Pointer;
begin
  if FBuffer = nil then
    raise ERaylibCompute.Create('TRaylibSSBO is not allocated.');
  Result := FBuffer.MapWrite;
end;

procedure TRaylibSSBO<T>.Unmap;
begin
  if FBuffer <> nil then
    FBuffer.Unmap;
end;

end.
