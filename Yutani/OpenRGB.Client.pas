{============================================================================*\
| OpenRGB.Client 1.0
|
| Lara Miriam Tamy Reschke / LaMitaOne
|
|
|
|   Zero-dependency Delphi client for the OpenRGB SDK network protocol       |
|   (TCP). It lets Delphi applications enumerate and drive every RGB device  |
|   that OpenRGB manages - motherboards, DRAM, GPUs, keyboards, mice, LED    |
|   strips and virtual devices alike - by speaking the same binary protocol  |
|   the official OpenRGB client uses.                                        |
|                                                                            |
|   PROTOCOL SUPPORT (SDK protocol versions 0 through 6)                     |
|   ----------------------------------------------------                     |
|   Covers every OpenRGB release from 0.3 up to 1.1 / current master:        |
|     v0  OpenRGB 0.3  initial (unversioned) protocol                        |
|     v1  OpenRGB 0.5  versioning handshake, vendor string,                  |
|                      DEVICE_LIST_UPDATED announcements                     |
|     v2  OpenRGB 0.6  profile controls (server side)                        |
|     v3  OpenRGB 0.7  mode brightness fields, SaveMode                      |
|     v4  OpenRGB 0.9  zone segments, plugin interface                       |
|     v5  OpenRGB 1.0rc zone/controller flags, LED display names             |
|     v6  OpenRGB 1.0  unique device IDs, ACK status packets, server name,   |
|                      per-zone modes, display names, configuration JSON     |
|                                                                            |
|   At connect time the client negotiates min(own version, server version)   |
|   and picks the matching wire format automatically, so the same code       |
|   talks to an ancient 0.3 server and to a current 1.x build.               |
|                                                                            |
|   SETUP                                                                    |
|   -----                                                                    |
|   1. Start OpenRGB and enable the SDK server:                              |
|        Settings -> SDK Server tab -> "Enable Server".                      |
|   2. Keep the default TCP port 6742 (that is "ORGB" on a phone keypad)     |
|      or change it there; connect to the same host/port below.              |
|   3. No RGB hardware at hand? Install the E1.31 plugin and create a        |
|      virtual receiver:                                                     |
|        Settings -> E1.31 -> add an E1.31 device (pick a universe and a     |
|        LED count, e.g. 60).                                                |
|      It shows up over the SDK as a "Virtual" controller with exactly       |
|      that LED count and can be driven end-to-end by this unit - the        |
|      standard zero-hardware test device for SDK clients.                   |
|                                                                            |
|   TYPICAL USAGE                                                            |
|   --------------                                                           |
|   var                                                                      |
|     Client: TOpenRGBClient;                                                |
|   begin                                                                    |
|     Client := TOpenRGBClient.Create(nil);                                  |
|     try                                                                    |
|       Client.Connect('127.0.0.1', 6742);                                   |
|       if Client.GetAllDevices > 0 then                                     |
|       begin                                                                |
|         // Custom mode enables per-LED color updates on the device:        |
|         Client.SetCustomMode(Client.Devices[0]);                           |
|         Client.SetDeviceColor(Client.Devices[0],                           |
|           TOpenRGBColor.Create(255, 0, 0));                                |
|         Client.SetSingleLED(Client.Devices[0], 0,                          |
|           TOpenRGBColor.Create(0, 255, 0));                                |
|       end;                                                                 |
|     finally                                                                |
|       Client.Free;                                                         |
|     end;                                                                   |
|   end.                                                                     |
|                                                                            |
|   NOTES                                                                    |
|   -----                                                                    |
|   - All calls are synchronous and block until the server answers.          |
|     Instances are NOT thread-safe: use one instance from one thread at a   |
|     time. TimeoutMs bounds every wait for a server response.               |
|   - OpenRGB stores colors in 0x00BBGGRR order (red in the lowest byte);    |
|     TOpenRGBColor hides that detail, see its documentation below.          |
|   - Wire format verified against the official OpenRGB documentation and    |
|     sources: Documentation/OpenRGBSDK.md, NetworkProtocol.h,               |
|     NetworkServer.cpp, RGBController.cpp (protocol 0, 5 and 6 eras).       |
|                                                                            |
|   SPDX-License-Identifier: MIT                                             |
\*============================================================================}
unit OpenRGB.Client;

interface

uses
  System.SysUtils,
  System.Classes,
  System.Types,
  System.UITypes,
  System.Generics.Collections,
  System.Net.Socket;

const
  { Default endpoint of the OpenRGB SDK server ("ORGB" on a phone keypad). }
  OPENRGB_DEFAULT_HOST = '127.0.0.1';
  OPENRGB_DEFAULT_PORT = 6742;

  { Fixed size of every packet header, in bytes. }
  OPENRGB_HEADER_SIZE = 16;

  { Hard limit for one payload, mirrored from the server (NetworkProtocol.h). }
  OPENRGB_MAX_PAYLOAD_SIZE = 8 * 1024 * 1024;

  { Highest protocol version this client speaks. The negotiated version is
    min(client, server) and every wire format is selected by it. }
  OPENRGB_CLIENT_PROTOCOL_VERSION = 6;

  { Default socket receive timeout in milliseconds. }
  OPENRGB_DEFAULT_TIMEOUT_MS = 3000;

  {--------------------------------------------------------------------------*
   | Packet IDs (NetworkProtocol.h packet enum, OpenRGBSDK.md packet table).  |
   | This numbering is used by every OpenRGB release: it is identical in the  |
   | protocol 0 era (2019 sources), in 0.9/1.0rc (protocol 5) and in 1.0/1.1  |
   | and current master (protocol 6), so no version switch is needed here.    |
   *--------------------------------------------------------------------------}
  PKT_REQUEST_CONTROLLER_COUNT      = 0;
  PKT_REQUEST_CONTROLLER_DATA       = 1;
  PKT_ACK                           = 10;
  PKT_REQUEST_PROTOCOL_VERSION      = 40;
  PKT_SET_CLIENT_NAME               = 50;
  PKT_SET_SERVER_NAME               = 51;
  PKT_DEVICE_LIST_UPDATED           = 100;
  PKT_DETECTION_STARTED             = 101;
  PKT_DETECTION_PROGRESS_CHANGED    = 102;
  PKT_DETECTION_COMPLETE            = 103;
  PKT_REQUEST_RESCAN_DEVICES        = 140;
  PKT_RGBCONTROLLER_RESIZEZONE      = 1000;
  PKT_RGBCONTROLLER_UPDATELEDS      = 1050;
  PKT_RGBCONTROLLER_UPDATEZONELEDS  = 1051;
  PKT_RGBCONTROLLER_UPDATESINGLELED = 1052;
  PKT_RGBCONTROLLER_SETCUSTOMMODE   = 1100;
  PKT_RGBCONTROLLER_UPDATEMODE      = 1101;
  PKT_RGBCONTROLLER_SAVEMODE        = 1102;
  PKT_RGBCONTROLLER_SIGNALUPDATE    = 1150;

  { Status codes carried by ACK packets (protocol 6+). }
  OPENRGB_STATUS_OK            = 0;
  OPENRGB_STATUS_ERROR_GENERIC = 1;

  { Zone type values as sent on the wire (RGBControllerInterface.h). }
  OPENRGB_ZONE_TYPE_SINGLE       = 0;
  OPENRGB_ZONE_TYPE_LINEAR       = 1;
  OPENRGB_ZONE_TYPE_MATRIX       = 2;
  OPENRGB_ZONE_TYPE_LINEAR_LOOP  = 3;
  OPENRGB_ZONE_TYPE_MATRIX_LOOP_X = 4;
  OPENRGB_ZONE_TYPE_MATRIX_LOOP_Y = 5;
  OPENRGB_ZONE_TYPE_SEGMENTED    = 6;

  { Mode flag bits (RGBControllerInterface.h). }
  OPENRGB_MODE_FLAG_HAS_SPEED               = 1 shl 0;
  OPENRGB_MODE_FLAG_HAS_DIRECTION_LR        = 1 shl 1;
  OPENRGB_MODE_FLAG_HAS_DIRECTION_UD        = 1 shl 2;
  OPENRGB_MODE_FLAG_HAS_DIRECTION_HV        = 1 shl 3;
  OPENRGB_MODE_FLAG_HAS_BRIGHTNESS          = 1 shl 4;
  OPENRGB_MODE_FLAG_HAS_PER_LED_COLOR       = 1 shl 5;
  OPENRGB_MODE_FLAG_HAS_MODE_SPECIFIC_COLOR = 1 shl 6;
  OPENRGB_MODE_FLAG_HAS_RANDOM_COLOR        = 1 shl 7;
  OPENRGB_MODE_FLAG_MANUAL_SAVE             = 1 shl 8;
  OPENRGB_MODE_FLAG_AUTOMATIC_SAVE          = 1 shl 9;
  OPENRGB_MODE_FLAG_REQUIRES_ENTIRE_DEVICE  = 1 shl 10;
  OPENRGB_MODE_FLAG_HAS_DIRECTION_DIAG      = 1 shl 11;

  { Mode direction values (RGBControllerInterface.h). }
  OPENRGB_MODE_DIRECTION_LEFT       = 0;
  OPENRGB_MODE_DIRECTION_RIGHT      = 1;
  OPENRGB_MODE_DIRECTION_UP         = 2;
  OPENRGB_MODE_DIRECTION_DOWN       = 3;
  OPENRGB_MODE_DIRECTION_HORIZONTAL = 4;
  OPENRGB_MODE_DIRECTION_VERTICAL   = 5;
  OPENRGB_MODE_DIRECTION_UP_LEFT    = 6;
  OPENRGB_MODE_DIRECTION_UP_RIGHT   = 7;
  OPENRGB_MODE_DIRECTION_DOWN_LEFT  = 8;
  OPENRGB_MODE_DIRECTION_DOWN_RIGHT = 9;

  { Mode color mode values (RGBControllerInterface.h). }
  OPENRGB_MODE_COLORS_NONE         = 0;
  OPENRGB_MODE_COLORS_PER_LED      = 1;
  OPENRGB_MODE_COLORS_MODE_SPECIFIC = 2;
  OPENRGB_MODE_COLORS_RANDOM       = 3;

  { Zone flag bits (protocol 5+, RGBControllerInterface.h). }
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURABLE_SIZE_EFFECTS_ONLY = 1 shl 0;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURABLE_SIZE              = 1 shl 1;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURABLE_NAME              = 1 shl 2;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURABLE_TYPE              = 1 shl 3;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURABLE_MATRIX_MAP        = 1 shl 4;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURABLE_SEGMENTS          = 1 shl 5;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURABLE_DEVICE_SPECIFIC   = 1 shl 6;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURED_SIZE                = 1 shl 12;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURED_NAME                = 1 shl 13;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURED_TYPE                = 1 shl 14;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURED_MATRIX_MAP          = 1 shl 15;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURED_SEGMENTS            = 1 shl 16;
  OPENRGB_ZONE_FLAG_MANUALLY_CONFIGURED_DEVICE_SPECIFIC     = 1 shl 17;
  OPENRGB_ZONE_FLAG_ZONE_GEOMETRY_MAY_CHANGE                = 1 shl 24;

type
  { Exceptions raised by this unit. All derive from EOpenRGBError so callers
    can catch every problem with a single handler. }
  EOpenRGBError           = class(Exception);
  EOpenRGBConnectionError = class(EOpenRGBError);
  EOpenRGBTimeoutError    = class(EOpenRGBError);
  EOpenRGBProtocolError   = class(EOpenRGBError);
  EOpenRGBServerError     = class(EOpenRGBError);

  {--------------------------------------------------------------------------*
   | TOpenRGBHeader - the fixed 16-byte packet header that precedes every    |
   | SDK message. Layout is little-endian on the wire:                       |
   |   0..3  magic 'ORGB'                                                    |
   |   4..7  device index / unique device ID (UInt32)                        |
   |   8..11 packet ID (UInt32)                                              |
   |   12..15 payload size in bytes (UInt32)                                 |
   *--------------------------------------------------------------------------}
  TOpenRGBHeader = packed record
  public
    Magic: array[0..3] of AnsiChar;
    DeviceIdx: UInt32;
    PacketID: UInt32;
    DataSize: UInt32;

    { Fills the record with the magic value 'ORGB' and the given fields. }
    class function Create(ADeviceIdx, APacketID, ADataSize: UInt32): TOpenRGBHeader; static;

    { Serializes the header into a 16 byte little-endian buffer. }
    function ToBytes: TBytes;
  end;

  {--------------------------------------------------------------------------*
   | TOpenRGBColor - simple RGB color.                                       |
   |                                                                         |
   | OpenRGB stores colors internally as RGBColor = 0x00BBGGRR, i.e. red in  |
   | the lowest byte. On the wire every color occupies 4 bytes in the order  |
   | R, G, B, 0 (little-endian image of the UInt32).                         |
   *--------------------------------------------------------------------------}
  TOpenRGBColor = record
  private
    FR: Byte;
    FG: Byte;
    FB: Byte;
  public
    { Creates a color from the three components. }
    class function Create(AR, AG, AB: Byte): TOpenRGBColor; static;

    { Converts from an FMX TAlphaColor ($AARRGGBB). The alpha channel is
      ignored; use ToAlphaColor to get a fully opaque color back. }
    class function FromAlphaColor(AColor: TAlphaColor): TOpenRGBColor; static;

    { Interprets a wire value in OpenRGB's 0x00BBGGRR layout. }
    class function FromWireUInt32(AValue: UInt32): TOpenRGBColor; static;

    { Returns a fully opaque FMX color ($FFRRGGBB). }
    function ToAlphaColor: TAlphaColor;

    { Returns the OpenRGB wire value (0x00BBGGRR, red in the lowest byte). }
    function ToWireUInt32: UInt32;

    { True when all components are zero. }
    function IsEmpty: Boolean;

    { Component-wise comparison. }
    function SameAs(const AOther: TOpenRGBColor): Boolean;

    { Returns the color as '#RRGGBB'. }
    function AsString: string;

    property R: Byte read FR write FR;
    property G: Byte read FG write FG;
    property B: Byte read FB write FB;
  end;

  { One entry of a zone matrix map. Map values are LED indices; cells without
    an LED contain -1. }
  TOpenRGBMatrix = class
  private
    FHeight: Integer;
    FWidth: Integer;
    FMap: TArray<Integer>;
  public
    constructor Create(AHeight, AWidth: Integer; const AMap: TArray<Integer>);

    { LED index for the given cell, or -1 when the cell has no LED. }
    function LedIndexAt(ARow, ACol: Integer): Integer;

    property Height: Integer read FHeight;
    property Width: Integer read FWidth;
    property Map: TArray<Integer> read FMap;
  end;

  { One segment of a zone (protocol 4+). }
  TOpenRGBSegment = class
  private
    FName: string;
    FTypeIndex: Integer;
    FStartIndex: Integer;
    FLedCount: Integer;
    FMatrix: TOpenRGBMatrix;
    FFlags: UInt32;
  public
    destructor Destroy; override;

    property Name: string read FName write FName;
    property TypeIndex: Integer read FTypeIndex write FTypeIndex;
    property StartIndex: Integer read FStartIndex write FStartIndex;
    property LedCount: Integer read FLedCount write FLedCount;
    property Matrix: TOpenRGBMatrix read FMatrix write FMatrix;
    property Flags: UInt32 read FFlags write FFlags;
  end;

  { One mode of a device (or of a zone, protocol 6+). Value is -1 when the
    connected server uses protocol 6+, which no longer transmits mode values. }
  TOpenRGBMode = class
  private
    FIndex: Integer;
    FName: string;
    FValue: Integer;
    FFlags: UInt32;
    FSpeedMin: UInt32;
    FSpeedMax: UInt32;
    FBrightnessMin: UInt32;
    FBrightnessMax: UInt32;
    FColorsMin: UInt32;
    FColorsMax: UInt32;
    FSpeed: UInt32;
    FBrightness: UInt32;
    FDirection: UInt32;
    FColorMode: UInt32;
    FColors: TArray<TOpenRGBColor>;
  public
    constructor Create;

    { True when the given flag bit is set. }
    function HasFlag(AFlag: UInt32): Boolean;

    { Convenience flag queries. }
    function HasSpeed: Boolean;
    function HasBrightness: Boolean;
    function HasDirectionLR: Boolean;
    function HasDirectionUD: Boolean;
    function HasDirectionHV: Boolean;
    function HasDirectionDiag: Boolean;
    function HasPerLedColor: Boolean;
    function HasModeSpecificColor: Boolean;
    function HasRandomColor: Boolean;

    property Index: Integer read FIndex write FIndex;
    property Name: string read FName write FName;
    property Value: Integer read FValue write FValue;
    property Flags: UInt32 read FFlags write FFlags;
    property SpeedMin: UInt32 read FSpeedMin write FSpeedMin;
    property SpeedMax: UInt32 read FSpeedMax write FSpeedMax;
    { Brightness fields are only transmitted by protocol 3+ servers. }
    property BrightnessMin: UInt32 read FBrightnessMin write FBrightnessMin;
    property BrightnessMax: UInt32 read FBrightnessMax write FBrightnessMax;
    property ColorsMin: UInt32 read FColorsMin write FColorsMin;
    property ColorsMax: UInt32 read FColorsMax write FColorsMax;
    property Speed: UInt32 read FSpeed write FSpeed;
    property Brightness: UInt32 read FBrightness write FBrightness;
    property Direction: UInt32 read FDirection write FDirection;
    property ColorMode: UInt32 read FColorMode write FColorMode;
    property Colors: TArray<TOpenRGBColor> read FColors write FColors;
  end;

  { One zone of a device. StartIndex is computed client-side as the sum of
    the LED counts of all preceding zones, matching the server's zone->start_idx. }
  TOpenRGBZone = class
  private
    FName: string;
    FZoneTypeIndex: Integer;
    FLedsMin: Integer;
    FLedsMax: Integer;
    FLedCount: Integer;
    FStartIndex: Integer;
    FMatrix: TOpenRGBMatrix;
    FSegments: TObjectList<TOpenRGBSegment>;
    FFlags: UInt32;
    FActiveMode: Integer;
    FModes: TObjectList<TOpenRGBMode>;
    FDisplayName: string;
  public
    constructor Create;
    destructor Destroy; override;

    property Name: string read FName write FName;
    property ZoneTypeIndex: Integer read FZoneTypeIndex write FZoneTypeIndex;
    property LedsMin: Integer read FLedsMin write FLedsMin;
    property LedsMax: Integer read FLedsMax write FLedsMax;
    property LedCount: Integer read FLedCount write FLedCount;
    property StartIndex: Integer read FStartIndex write FStartIndex;
    property Matrix: TOpenRGBMatrix read FMatrix write FMatrix;
    property Segments: TObjectList<TOpenRGBSegment> read FSegments;
    property Flags: UInt32 read FFlags write FFlags;
    { Only populated for protocol 6+ servers that expose per-zone modes. }
    property ActiveMode: Integer read FActiveMode write FActiveMode;
    property Modes: TObjectList<TOpenRGBMode> read FModes;
    property DisplayName: string read FDisplayName write FDisplayName;
  end;

  { One LED of a device. }
  TOpenRGBLED = class
  private
    FName: string;
    FValue: UInt32;
    FDisplayName: string;
  public
    property Name: string read FName write FName;
    { Device specific LED value. Protocol 6 servers no longer send it. }
    property Value: UInt32 read FValue write FValue;
    { Human readable alternative name (protocol 5+). }
    property DisplayName: string read FDisplayName write FDisplayName;
  end;



  { One RGB controller (device) on the OpenRGB server. DeviceID is the value
    used in packet headers: the list index for protocol <= 5 servers, the
    server-assigned unique ID for protocol 6+ servers. }
  TOpenRGBDevice = class
  private
    FDeviceID: UInt32;
    FName: string;
    FVendor: string;
    FDescription: string;
    FVersion: string;
    FSerial: string;
    FLocation: string;
    FDisplayName: string;
    FConfiguration: string;
    FDeviceTypeIndex: Integer;
    FActiveMode: Integer;
    FFlags: UInt32;
    FModes: TObjectList<TOpenRGBMode>;
    FZones: TObjectList<TOpenRGBZone>;
    FLEDs: TObjectList<TOpenRGBLED>;
    FColors: TArray<TOpenRGBColor>;
    function GetDeviceTypeName: string;
  public
    constructor Create;
    destructor Destroy; override;

    { Total number of LEDs on this device. }
    function LedCount: Integer;

    { First zone with the given name (case insensitive), or nil. }
    function FindZone(const AName: string): TOpenRGBZone;

    { First mode with the given name (case insensitive), or nil. }
    function FindMode(const AName: string): TOpenRGBMode;

    { Name of the active mode, or '' when the device has no modes. }
    function ActiveModeName: string;

    property DeviceID: UInt32 read FDeviceID write FDeviceID;
    property Name: string read FName write FName;
    property Vendor: string read FVendor write FVendor;
    property Description: string read FDescription write FDescription;
    property Version: string read FVersion write FVersion;
    property Serial: string read FSerial write FSerial;
    property Location: string read FLocation write FLocation;
    { Friendly display name (protocol 6+ servers only). }
    property DisplayName: string read FDisplayName write FDisplayName;
    { Device specific configuration JSON (protocol 6+ servers only). }
    property Configuration: string read FConfiguration write FConfiguration;
    property DeviceTypeIndex: Integer read FDeviceTypeIndex write FDeviceTypeIndex;
    property DeviceTypeName: string read GetDeviceTypeName;
    property ActiveMode: Integer read FActiveMode write FActiveMode;
    { Controller flags (protocol 5+ servers only). }
    property Flags: UInt32 read FFlags write FFlags;
    property Modes: TObjectList<TOpenRGBMode> read FModes;
    property Zones: TObjectList<TOpenRGBZone> read FZones;
    property LEDs: TObjectList<TOpenRGBLED> read FLEDs;
    { Snapshot of the device colors as of the last GetAllDevices call. }
    property Colors: TArray<TOpenRGBColor> read FColors write FColors;
  end;

  {--------------------------------------------------------------------------*
   | TOpenRGBBytesBuilder - assembles little-endian OpenRGB payloads.        |
   *--------------------------------------------------------------------------}
  TOpenRGBBytesBuilder = class
  private
    FBuf: TBytes;
    FLen: Integer;
    procedure Grow(AMinExtra: Integer);
  public
    procedure PutU8(AValue: Byte);
    procedure PutU16(AValue: Word);
    procedure PutU32(AValue: UInt32);
    procedure PutBytes(const AValue: TBytes);
    { Appends 4 bytes in wire order: R, G, B, 0. }
    procedure PutColor(const AValue: TOpenRGBColor);
    { Appends a length prefixed string: UInt16 length (including the null
      terminator) + UTF-8 bytes + $00. This is the encoding used by every
      string field inside the controller description. }
    procedure PutString(const AValue: string);
    { Overwrites 4 bytes at the given offset (little-endian). Used to patch
      data_size fields after the payload length is known. }
    procedure PatchU32(AOffset: Integer; AValue: UInt32);
    function ToBytes: TBytes;
    function Size: Integer;
  end;

  {--------------------------------------------------------------------------*
   | TOpenRGBBytesReader - reads little-endian OpenRGB payloads with bounds  |
   | checking. Every overrun raises EOpenRGBProtocolError.                   |
   *--------------------------------------------------------------------------}
  TOpenRGBBytesReader = class
  private
    FData: TBytes;
    FPos: Integer;
    procedure Need(ACount: Integer);
  public
    constructor Create(const AData: TBytes);
    function ReadU8: Byte;
    function ReadU16: Word;
    function ReadU32: UInt32;
    function ReadI32: Integer;
    function ReadBytes(ACount: Integer): TBytes;
    { Reads a UInt16 length prefixed, null terminated UTF-8 string (the
      encoding of every string field in the controller description). }
    function ReadString: string;
    { Reads a UInt32 length prefixed, null terminated UTF-8 string (used for
      the device configuration field of protocol 6+). }
    function ReadSizedString: string;
    function ReadColor: TOpenRGBColor;
    function ReadColors(ACount: Integer): TArray<TOpenRGBColor>;
    function Remaining: Integer;
  end;

  {--------------------------------------------------------------------------*
   | TOpenRGBClient - synchronous OpenRGB SDK client.                        |
   |                                                                         |
   | Typical usage:                                                          |
   |   Client := TOpenRGBClient.Create(nil);                                 |
   |   Client.Connect('127.0.0.1', 6742);                                    |
   |   Client.GetAllDevices;                                                 |
   |   Client.SetDeviceColor(Client.Devices[0], TOpenRGBColor.Create(255, 0, 0));
   |   Client.Disconnect;                                                    |
   *--------------------------------------------------------------------------}
  TOpenRGBClient = class(TComponent)
  private
    FSocket: TSocket;
    FHost: string;
    FPort: Word;
    FTimeoutMs: Integer;
    FClientName: string;
    FConnected: Boolean;
    FProtocolVersion: Integer;
    FServerProtocolVersion: Integer;
    FServerName: string;
    FWaitForAck: Boolean;
    FDeviceListDirty: Boolean;
    FDevices: TObjectList<TOpenRGBDevice>;
    { Traffic counters (reset by Connect). Exposed as PacketsSent/Received so
      applications can display stream activity, e.g. a packets-per-second
      readout in an effect engine. }
    FPacketsSent: Int64;
    FPacketsReceived: Int64;
    procedure CheckConnected;
    function RequireDeviceByIndex(ADeviceIndex: Integer): TOpenRGBDevice;
    procedure SendAll(const ABuffer: TBytes);
    procedure ReadExact(var ABuffer: TBytes; ACount: Integer);
    procedure SendPacket(ADeviceID, APacketID: UInt32; const APayload: TBytes);
    procedure ReceivePacket(out ADeviceID, APacketID: UInt32; out APayload: TBytes;
      const AExpected: array of UInt32);
    class function PacketIsExpected(const AExpected: array of UInt32;
      APacketID: UInt32): Boolean; static;
    procedure WaitAck;
    function RequestServerProtocolVersion: Integer;
    procedure SendClientName;
    procedure ParseDeviceData(const AData: TBytes; AProtocolVersion: Integer;
      ADeviceID: UInt32);
    procedure ParseModeBlock(AReader: TOpenRGBBytesReader; AProtocolVersion: Integer;
      AMode: TOpenRGBMode);
    procedure ParseZoneBlock(AReader: TOpenRGBBytesReader; AProtocolVersion: Integer;
      AZone: TOpenRGBZone);
    function ParseMatrix(AReader: TOpenRGBBytesReader): TOpenRGBMatrix;
    procedure WriteModeBlock(ABuilder: TOpenRGBBytesBuilder; AProtocolVersion: Integer;
      AMode: TOpenRGBMode);
    procedure SetHost(const AValue: string);
    procedure SetPort(const AValue: Word);
    procedure SetTimeoutMs(const AValue: Integer);
    procedure CheckDevice(ADevice: TOpenRGBDevice);
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;

    { Opens the TCP connection, negotiates the protocol version and sends the
      client name. Raises EOpenRGBConnectionError when the server cannot be
      reached. }
    procedure Connect; overload;

    { Same as Connect, but also updates Host and Port first. }
    procedure Connect(const AHost: string; APort: Word); overload;

    { Closes the connection and clears the device list. }
    procedure Disconnect;

    { Downloads the controller count and every controller description from
      the server and fills Devices. Returns the number of devices. }
    function GetAllDevices: Integer;

    { Sets every LED of the device to the same color (UPDATELEDS). }
    procedure SetDeviceColor(ADevice: TOpenRGBDevice;
      const AColor: TOpenRGBColor); overload;

    { Sets the color of every LED (UPDATELEDS). Length(AColors) must equal
      the device LED count. }
    procedure SetDeviceColors(ADevice: TOpenRGBDevice;
      const AColors: array of TOpenRGBColor); overload;

    { Sets the colors of one zone (UPDATEZONELEDS). Length(AColors) must
      equal the zone LED count. }
    procedure SetZoneColors(ADevice: TOpenRGBDevice; AZoneIndex: Integer;
      const AColors: array of TOpenRGBColor); overload;

    { Sets the color of a single LED (UPDATESINGLELED). }
    procedure SetSingleLED(ADevice: TOpenRGBDevice; ALedIndex: Integer;
      const AColor: TOpenRGBColor); overload;

    { Switches the device to its custom mode (SETCUSTOMMODE), which enables
      per-LED color updates. Call this once before SetDeviceColor unless the
      device is already in custom mode. }
    procedure SetCustomMode(ADevice: TOpenRGBDevice); overload;

    { Activates one of the device's hardware modes (UPDATEMODE). The protocol
      has no lightweight "activate by index" command: activating a mode means
      pushing its full mode block back to the server, exactly as parsed by
      GetAllDevices, which switches the device to that mode with its current
      speed/direction/colors. }
    procedure ActivateMode(ADevice: TOpenRGBDevice;
      AModeIndex: Integer); overload;

    { Convenience overloads that address a device by its position in Devices
      (the same order the server reported). They raise EOpenRGBError for an
      out of range index. }
    procedure SetDeviceColor(ADeviceIndex: Integer;
      const AColor: TOpenRGBColor); overload;
    procedure SetDeviceColors(ADeviceIndex: Integer;
      const AColors: array of TOpenRGBColor); overload;
    procedure SetZoneColors(ADeviceIndex, AZoneIndex: Integer;
      const AColors: array of TOpenRGBColor); overload;
    procedure SetSingleLED(ADeviceIndex, ALedIndex: Integer;
      const AColor: TOpenRGBColor); overload;
    procedure SetCustomMode(ADeviceIndex: Integer); overload;
    procedure ActivateMode(ADeviceIndex, AModeIndex: Integer); overload;

    { Applies a mode including its current settings and colors (UPDATEMODE).
      The mode block sent back to the server mirrors exactly what the server
      sent, so the recommended flow is: GetAllDevices, edit the fields of
      Devices[i].Modes[j], then UpdateMode(device, j). }
    procedure UpdateMode(ADevice: TOpenRGBDevice; AModeIndex: Integer);

    { Persists a mode on the server (SAVEMODE). }
    procedure SaveMode(ADevice: TOpenRGBDevice; AModeIndex: Integer);

    { Changes the LED count of a resizable zone (RESIZEZONE). }
    procedure ResizeZone(ADevice: TOpenRGBDevice; AZoneIndex, ANewSize: Integer);

    { Asks the server to rescan its devices (REQUEST_RESCAN_DEVICES). The
      DeviceListDirty flag turns true once the server announces a new list. }
    procedure RequestRescanDevices;

    { True after a successful Connect. }
    property Connected: Boolean read FConnected;

    { Total SDK packets sent/received on the current connection (reset by
      Connect). Useful for packets-per-second readouts while streaming. }
    property PacketsSent: Int64 read FPacketsSent;
    property PacketsReceived: Int64 read FPacketsReceived;

    { Protocol version used for all wire formats: min(client, server). }
    property ProtocolVersion: Integer read FProtocolVersion;

    { Highest version reported by the server (0 for very old servers that do
      not answer the version request). }
    property ServerProtocolVersion: Integer read FServerProtocolVersion;

    { Server name string (protocol 6+ servers only). }
    property ServerName: string read FServerName;

    { When True (default), fire-and-forget commands wait for the protocol 6+
      ACK so that server side errors surface as EOpenRGBServerError. }
    property WaitForAck: Boolean read FWaitForAck write FWaitForAck;

    { Set when the server announced that its device list changed (protocol
      1+). Call GetAllDevices again to resynchronize. }
    property DeviceListDirty: Boolean read FDeviceListDirty write FDeviceListDirty;

    property Host: string read FHost write SetHost;
    property Port: Word read FPort write SetPort;
    { Socket receive timeout in milliseconds; also bounds every wait for a
      response packet. Must be > 0. }
    property TimeoutMs: Integer read FTimeoutMs write SetTimeoutMs;
    { Name announced to the server with SET_CLIENT_NAME. }
    property ClientName: string read FClientName write FClientName;

    { Devices from the last successful GetAllDevices call. }
    property Devices: TObjectList<TOpenRGBDevice> read FDevices;
  end;

{ Human readable names for the wire level device type index. }
function OpenRGBDeviceTypeToString(AType: Integer): string;

{ Human readable name for a zone type index. }
function OpenRGBZoneTypeToString(AValue: Integer): string;

{ Human readable name for an ACK status code. }
function OpenRGBStatusToString(AStatus: UInt32): string;

implementation

uses
  System.Math;

resourcestring
  SOpenRGBNotConnected    = 'Not connected. Call Connect first.';
  SOpenRGBAlreadyConnected = 'Client is already connected. Call Disconnect first.';
  SOpenRGBBadTimeout      = 'TimeoutMs must be greater than zero.';
  SOpenRGBBadPort         = 'Port must be between 1 and 65535.';
  SOpenRGBNoDevice        = 'Device object is nil.';
  SOpenRGBBadDevice       = 'Device does not belong to this client''s last device list.';
  SOpenRGBBadDeviceIndex  = 'Device index %d is out of range (client holds %d devices).';
  SOpenRGBBadModeIndex    = 'Mode index %d is out of range (device has %d modes).';
  SOpenRGBBadZoneIndex    = 'Zone index %d is out of range (device has %d zones).';
  SOpenRGBBadLedIndex     = 'LED index %d is out of range (device has %d LEDs).';
  SOpenRGBBadColorCount   = 'Expected %d colors (one per LED), got %d.';
  SOpenRGBBadZoneColorCount = 'Expected %d colors (one per zone LED), got %d.';

{============================================================================*\
| Little-endian helpers                                                      |
\*============================================================================}

function UInt32ToBytes(AValue: UInt32): TBytes;
begin
  SetLength(Result, 4);
  Result[0] := Byte(AValue and $FF);
  Result[1] := Byte((AValue shr 8) and $FF);
  Result[2] := Byte((AValue shr 16) and $FF);
  Result[3] := Byte((AValue shr 24) and $FF);
end;

function RawBytesToString(const AData: TBytes): string;
var
  EndIdx: Integer;
begin
  { Raw strings (client name, server name, configuration) are UTF-8 with a
    trailing null terminator and no length prefix. }
  EndIdx := Length(AData);
  while (EndIdx > 0) and (AData[EndIdx - 1] = 0) do
    Dec(EndIdx);
  if EndIdx = 0 then
    Exit('');
  Result := TEncoding.UTF8.GetString(AData, 0, EndIdx);
end;

{============================================================================*\
| TOpenRGBHeader                                                             |
\*============================================================================}

class function TOpenRGBHeader.Create(ADeviceIdx, APacketID,
  ADataSize: UInt32): TOpenRGBHeader;
begin
  Result.Magic[0] := 'O';
  Result.Magic[1] := 'R';
  Result.Magic[2] := 'G';
  Result.Magic[3] := 'B';
  Result.DeviceIdx := ADeviceIdx;
  Result.PacketID := APacketID;
  Result.DataSize := ADataSize;
end;

function TOpenRGBHeader.ToBytes: TBytes;
begin
  SetLength(Result, OPENRGB_HEADER_SIZE);
  Result[0] := Byte(Magic[0]);
  Result[1] := Byte(Magic[1]);
  Result[2] := Byte(Magic[2]);
  Result[3] := Byte(Magic[3]);
  Result[4] := Byte(DeviceIdx and $FF);
  Result[5] := Byte((DeviceIdx shr 8) and $FF);
  Result[6] := Byte((DeviceIdx shr 16) and $FF);
  Result[7] := Byte((DeviceIdx shr 24) and $FF);
  Result[8] := Byte(PacketID and $FF);
  Result[9] := Byte((PacketID shr 8) and $FF);
  Result[10] := Byte((PacketID shr 16) and $FF);
  Result[11] := Byte((PacketID shr 24) and $FF);
  Result[12] := Byte(DataSize and $FF);
  Result[13] := Byte((DataSize shr 8) and $FF);
  Result[14] := Byte((DataSize shr 16) and $FF);
  Result[15] := Byte((DataSize shr 24) and $FF);
end;

{============================================================================*\
| TOpenRGBColor                                                              |
\*============================================================================}

class function TOpenRGBColor.Create(AR, AG, AB: Byte): TOpenRGBColor;
begin
  Result.FR := AR;
  Result.FG := AG;
  Result.FB := AB;
end;

class function TOpenRGBColor.FromAlphaColor(AColor: TAlphaColor): TOpenRGBColor;
begin
  Result.FR := Byte((AColor shr 16) and $FF);
  Result.FG := Byte((AColor shr 8) and $FF);
  Result.FB := Byte(AColor and $FF);
end;

class function TOpenRGBColor.FromWireUInt32(AValue: UInt32): TOpenRGBColor;
begin
  { Wire layout: 0x00BBGGRR - red in the lowest byte. }
  Result.FR := Byte(AValue and $FF);
  Result.FG := Byte((AValue shr 8) and $FF);
  Result.FB := Byte((AValue shr 16) and $FF);
end;

function TOpenRGBColor.ToAlphaColor: TAlphaColor;
begin
  Result := TAlphaColor($FF000000 or (Cardinal(FR) shl 16) or
    (Cardinal(FG) shl 8) or Cardinal(FB));
end;

function TOpenRGBColor.ToWireUInt32: UInt32;
begin
  Result := (Cardinal(FB) shl 16) or (Cardinal(FG) shl 8) or Cardinal(FR);
end;

function TOpenRGBColor.IsEmpty: Boolean;
begin
  Result := (FR = 0) and (FG = 0) and (FB = 0);
end;

function TOpenRGBColor.SameAs(const AOther: TOpenRGBColor): Boolean;
begin
  Result := (FR = AOther.FR) and (FG = AOther.FG) and (FB = AOther.FB);
end;

function TOpenRGBColor.AsString: string;
begin
  Result := Format('#%.2x%.2x%.2x', [FR, FG, FB]);
end;

{============================================================================*\
| TOpenRGBBytesBuilder                                                       |
\*============================================================================}

procedure TOpenRGBBytesBuilder.Grow(AMinExtra: Integer);
var
  NewLen: Integer;
begin
  if FLen + AMinExtra > Length(FBuf) then
  begin
    NewLen := Max(64, (FLen + AMinExtra) * 2);
    SetLength(FBuf, NewLen);
  end;
end;

procedure TOpenRGBBytesBuilder.PutU8(AValue: Byte);
begin
  Grow(1);
  FBuf[FLen] := AValue;
  Inc(FLen);
end;

{ All multi-byte integers are appended little-endian (least significant byte
  first), which is the byte order the OpenRGB server expects on the wire. }

procedure TOpenRGBBytesBuilder.PutU16(AValue: Word);
begin
  Grow(2);
  FBuf[FLen] := Byte(AValue and $FF);
  FBuf[FLen + 1] := Byte((AValue shr 8) and $FF);
  Inc(FLen, 2);
end;

procedure TOpenRGBBytesBuilder.PutU32(AValue: UInt32);
begin
  Grow(4);
  FBuf[FLen] := Byte(AValue and $FF);
  FBuf[FLen + 1] := Byte((AValue shr 8) and $FF);
  FBuf[FLen + 2] := Byte((AValue shr 16) and $FF);
  FBuf[FLen + 3] := Byte((AValue shr 24) and $FF);
  Inc(FLen, 4);
end;

procedure TOpenRGBBytesBuilder.PutBytes(const AValue: TBytes);
begin
  if Length(AValue) > 0 then
  begin
    Grow(Length(AValue));
    Move(AValue[0], FBuf[FLen], Length(AValue));
    Inc(FLen, Length(AValue));
  end;
end;

procedure TOpenRGBBytesBuilder.PutColor(const AValue: TOpenRGBColor);
begin
  PutU8(AValue.R);
  PutU8(AValue.G);
  PutU8(AValue.B);
  PutU8(0);
end;

procedure TOpenRGBBytesBuilder.PutString(const AValue: string);
var
  Utf8: TBytes;
begin
  Utf8 := TEncoding.UTF8.GetBytes(AValue);
  { The length prefix counts the null terminator as well. }
  PutU16(UInt16(Length(Utf8) + 1));
  PutBytes(Utf8);
  PutU8(0);
end;

procedure TOpenRGBBytesBuilder.PatchU32(AOffset: Integer; AValue: UInt32);
begin
  if (AOffset < 0) or (AOffset + 4 > FLen) then
    raise EOpenRGBProtocolError.Create('PatchU32 offset out of range.');
  FBuf[AOffset] := Byte(AValue and $FF);
  FBuf[AOffset + 1] := Byte((AValue shr 8) and $FF);
  FBuf[AOffset + 2] := Byte((AValue shr 16) and $FF);
  FBuf[AOffset + 3] := Byte((AValue shr 24) and $FF);
end;

function TOpenRGBBytesBuilder.ToBytes: TBytes;
begin
  SetLength(Result, FLen);
  if FLen > 0 then
    Move(FBuf[0], Result[0], FLen);
end;

function TOpenRGBBytesBuilder.Size: Integer;
begin
  Result := FLen;
end;

{============================================================================*\
| TOpenRGBBytesReader                                                        |
\*============================================================================}

constructor TOpenRGBBytesReader.Create(const AData: TBytes);
begin
  inherited Create;
  FData := AData;
  FPos := 0;
end;

procedure TOpenRGBBytesReader.Need(ACount: Integer);
begin
  if (ACount < 0) or (FPos + ACount > Length(FData)) then
    raise EOpenRGBProtocolError.CreateFmt(
      'Unexpected end of OpenRGB payload (needed %d bytes, %d remaining).',
      [ACount, Length(FData) - FPos]);
end;

function TOpenRGBBytesReader.ReadU8: Byte;
begin
  Need(1);
  Result := FData[FPos];
  Inc(FPos);
end;

function TOpenRGBBytesReader.ReadU16: Word;
begin
  Need(2);
  Result := Word(FData[FPos]) or (Word(FData[FPos + 1]) shl 8);
  Inc(FPos, 2);
end;

{ Little-endian read: the first byte on the wire is the least significant
  one. Need() guarantees the bounds check before any indexing happens. }

function TOpenRGBBytesReader.ReadU32: UInt32;
begin
  Need(4);
  Result := UInt32(FData[FPos]) or (UInt32(FData[FPos + 1]) shl 8) or
    (UInt32(FData[FPos + 2]) shl 16) or (UInt32(FData[FPos + 3]) shl 24);
  Inc(FPos, 4);
end;

function TOpenRGBBytesReader.ReadI32: Integer;
begin
  Result := Integer(ReadU32);
end;

function TOpenRGBBytesReader.ReadBytes(ACount: Integer): TBytes;
begin
  Need(ACount);
  SetLength(Result, ACount);
  if ACount > 0 then
    Move(FData[FPos], Result[0], ACount);
  Inc(FPos, ACount);
end;

function TOpenRGBBytesReader.ReadString: string;
var
  Len: Integer;
  Raw: TBytes;
  EndIdx: Integer;
begin
  Len := ReadU16;
  if Len = 0 then
    Exit('');
  Raw := ReadBytes(Len);
  { The length includes the null terminator. }
  EndIdx := Length(Raw);
  while (EndIdx > 0) and (Raw[EndIdx - 1] = 0) do
    Dec(EndIdx);
  if EndIdx = 0 then
    Exit('');
  Result := TEncoding.UTF8.GetString(Raw, 0, EndIdx);
end;

function TOpenRGBBytesReader.ReadSizedString: string;
var
  Len: Integer;
begin
  Len := Integer(ReadU32);
  if Len = 0 then
    Exit('');
  Result := RawBytesToString(ReadBytes(Len));
end;

function TOpenRGBBytesReader.ReadColor: TOpenRGBColor;
var
  R, G: Byte;
begin
  { Wire order: R, G, B and one unused byte. }
  R := ReadU8;
  G := ReadU8;
  Result := TOpenRGBColor.Create(R, G, ReadU8);
  ReadU8;
end;

function TOpenRGBBytesReader.ReadColors(ACount: Integer): TArray<TOpenRGBColor>;
var
  I: Integer;
begin
  SetLength(Result, ACount);
  for I := 0 to ACount - 1 do
    Result[I] := ReadColor;
end;

function TOpenRGBBytesReader.Remaining: Integer;
begin
  Result := Length(FData) - FPos;
end;

{============================================================================*\
| Name helpers                                                               |
\*============================================================================}

function OpenRGBDeviceTypeToString(AType: Integer): string;
begin
  { Index order from RGBControllerInterface.h (DEVICE_TYPE_* enum), names
    from RGBController::DeviceTypeToString (RGBController.cpp). }
  case AType of
    0: Result := 'Motherboard';
    1: Result := 'DRAM';
    2: Result := 'GPU';
    3: Result := 'Cooler';
    4: Result := 'LED Strip';
    5: Result := 'Keyboard';
    6: Result := 'Mouse';
    7: Result := 'Mousemat';
    8: Result := 'Headset';
    9: Result := 'Headset Stand';
    10: Result := 'Gamepad';
    11: Result := 'Light';
    12: Result := 'Speaker';
    13: Result := 'Virtual';
    14: Result := 'Storage';
    15: Result := 'Case';
    16: Result := 'Microphone';
    17: Result := 'Accessory';
    18: Result := 'Keypad';
    19: Result := 'Laptop';
    20: Result := 'Monitor';
  else
    Result := 'Unknown';
  end;
end;

function OpenRGBZoneTypeToString(AValue: Integer): string;
begin
  case AValue of
    OPENRGB_ZONE_TYPE_SINGLE: Result := 'Single';
    OPENRGB_ZONE_TYPE_LINEAR: Result := 'Linear';
    OPENRGB_ZONE_TYPE_MATRIX: Result := 'Matrix';
    OPENRGB_ZONE_TYPE_LINEAR_LOOP: Result := 'Linear loop';
    OPENRGB_ZONE_TYPE_MATRIX_LOOP_X: Result := 'Matrix loop (X)';
    OPENRGB_ZONE_TYPE_MATRIX_LOOP_Y: Result := 'Matrix loop (Y)';
    OPENRGB_ZONE_TYPE_SEGMENTED: Result := 'Segmented';
  else
    Result := Format('Zone type %d', [AValue]);
  end;
end;

function OpenRGBStatusToString(AStatus: UInt32): string;
begin
  case AStatus of
    OPENRGB_STATUS_OK: Result := 'OK';
    OPENRGB_STATUS_ERROR_GENERIC: Result := 'Generic error';
    2: Result := 'Unsupported error';
    3: Result := 'Not allowed error';
    4: Result := 'Invalid device ID or index';
    5: Result := 'Invalid data';
  else
    Result := Format('Status %d', [AStatus]);
  end;
end;

{============================================================================*\
| TOpenRGBMatrix                                                             |
\*============================================================================}

constructor TOpenRGBMatrix.Create(AHeight, AWidth: Integer; const AMap: TArray<Integer>);
begin
  inherited Create;
  FHeight := AHeight;
  FWidth := AWidth;
  FMap := AMap;
end;

function TOpenRGBMatrix.LedIndexAt(ARow, ACol: Integer): Integer;
begin
  if (ARow < 0) or (ARow >= FHeight) or (ACol < 0) or (ACol >= FWidth) then
    raise EOpenRGBError.CreateFmt('Matrix cell (%d, %d) is out of range.',
      [ARow, ACol]);
  Result := FMap[ARow * FWidth + ACol];
end;

{============================================================================*\
| TOpenRGBSegment / TOpenRGBZone                                             |
\*============================================================================}

destructor TOpenRGBSegment.Destroy;
begin
  FreeAndNil(FMatrix);
  inherited;
end;

constructor TOpenRGBZone.Create;
begin
  inherited Create;
  FSegments := TObjectList<TOpenRGBSegment>.Create(True);
  FModes := TObjectList<TOpenRGBMode>.Create(True);
  FActiveMode := -1;
end;

destructor TOpenRGBZone.Destroy;
begin
  FreeAndNil(FMatrix);
  FreeAndNil(FSegments);
  FreeAndNil(FModes);
  inherited;
end;

{============================================================================*\
| TOpenRGBMode                                                               |
\*============================================================================}

constructor TOpenRGBMode.Create;
begin
  inherited Create;
  FValue := -1;
end;

function TOpenRGBMode.HasFlag(AFlag: UInt32): Boolean;
begin
  Result := (FFlags and AFlag) = AFlag;
end;

function TOpenRGBMode.HasSpeed: Boolean;
begin
  Result := HasFlag(OPENRGB_MODE_FLAG_HAS_SPEED);
end;

function TOpenRGBMode.HasBrightness: Boolean;
begin
  Result := HasFlag(OPENRGB_MODE_FLAG_HAS_BRIGHTNESS);
end;

function TOpenRGBMode.HasDirectionLR: Boolean;
begin
  Result := HasFlag(OPENRGB_MODE_FLAG_HAS_DIRECTION_LR);
end;

function TOpenRGBMode.HasDirectionUD: Boolean;
begin
  Result := HasFlag(OPENRGB_MODE_FLAG_HAS_DIRECTION_UD);
end;

function TOpenRGBMode.HasDirectionHV: Boolean;
begin
  Result := HasFlag(OPENRGB_MODE_FLAG_HAS_DIRECTION_HV);
end;

function TOpenRGBMode.HasDirectionDiag: Boolean;
begin
  Result := HasFlag(OPENRGB_MODE_FLAG_HAS_DIRECTION_DIAG);
end;

function TOpenRGBMode.HasPerLedColor: Boolean;
begin
  Result := HasFlag(OPENRGB_MODE_FLAG_HAS_PER_LED_COLOR);
end;

function TOpenRGBMode.HasModeSpecificColor: Boolean;
begin
  Result := HasFlag(OPENRGB_MODE_FLAG_HAS_MODE_SPECIFIC_COLOR);
end;

function TOpenRGBMode.HasRandomColor: Boolean;
begin
  Result := HasFlag(OPENRGB_MODE_FLAG_HAS_RANDOM_COLOR);
end;

{============================================================================*\
| TOpenRGBDevice                                                             |
\*============================================================================}

constructor TOpenRGBDevice.Create;
begin
  inherited Create;
  FModes := TObjectList<TOpenRGBMode>.Create(True);
  FZones := TObjectList<TOpenRGBZone>.Create(True);
  FLEDs := TObjectList<TOpenRGBLED>.Create(True);
  FActiveMode := -1;
end;

destructor TOpenRGBDevice.Destroy;
begin
  FreeAndNil(FModes);
  FreeAndNil(FZones);
  FreeAndNil(FLEDs);
  inherited;
end;

function TOpenRGBDevice.LedCount: Integer;
begin
  Result := FLEDs.Count;
end;

function TOpenRGBDevice.GetDeviceTypeName: string;
begin
  Result := OpenRGBDeviceTypeToString(FDeviceTypeIndex);
end;

function TOpenRGBDevice.FindZone(const AName: string): TOpenRGBZone;
var
  I: Integer;
begin
  Result := nil;
  for I := 0 to FZones.Count - 1 do
    if SameText(FZones[I].Name, AName) then
      Exit(FZones[I]);
end;

function TOpenRGBDevice.FindMode(const AName: string): TOpenRGBMode;
var
  I: Integer;
begin
  Result := nil;
  for I := 0 to FModes.Count - 1 do
    if SameText(FModes[I].Name, AName) then
      Exit(FModes[I]);
end;

function TOpenRGBDevice.ActiveModeName: string;
begin
  if (FActiveMode >= 0) and (FActiveMode < FModes.Count) then
    Result := FModes[FActiveMode].Name
  else
    Result := '';
end;

{============================================================================*\
| TOpenRGBClient - lifecycle and properties                                  |
\*============================================================================}

constructor TOpenRGBClient.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  FHost := OPENRGB_DEFAULT_HOST;
  FPort := OPENRGB_DEFAULT_PORT;
  FTimeoutMs := OPENRGB_DEFAULT_TIMEOUT_MS;
  FClientName := 'Delphi OpenRGB Client';
  FWaitForAck := True;
  FProtocolVersion := 0;
  FServerProtocolVersion := 0;
  FDevices := TObjectList<TOpenRGBDevice>.Create(True);
end;

destructor TOpenRGBClient.Destroy;
begin
  Disconnect;
  FreeAndNil(FDevices);
  inherited;
end;

procedure TOpenRGBClient.SetHost(const AValue: string);
begin
  if FConnected then
    raise EOpenRGBError.Create(SOpenRGBAlreadyConnected);
  FHost := AValue;
end;

procedure TOpenRGBClient.SetPort(const AValue: Word);
begin
  if FConnected then
    raise EOpenRGBError.Create(SOpenRGBAlreadyConnected);
  FPort := AValue;
end;

procedure TOpenRGBClient.SetTimeoutMs(const AValue: Integer);
begin
  if AValue <= 0 then
    raise EOpenRGBError.Create(SOpenRGBBadTimeout);
  FTimeoutMs := AValue;
  if FSocket <> nil then
    FSocket.ReceiveTimeout := FTimeoutMs;
end;

{============================================================================*\
| TOpenRGBClient - socket core                                               |
\*============================================================================}

procedure TOpenRGBClient.CheckConnected;
begin
  if (not FConnected) or (FSocket = nil) then
    raise EOpenRGBConnectionError.Create(SOpenRGBNotConnected);
end;

procedure TOpenRGBClient.SendAll(const ABuffer: TBytes);
begin
  if Length(ABuffer) = 0 then
    Exit;
  try
    FSocket.Send(ABuffer, 0, Length(ABuffer));
  except
    on E: Exception do
      raise EOpenRGBConnectionError.CreateFmt(
        'Failed to send data to OpenRGB: %s', [E.Message]);
  end;
end;

procedure TOpenRGBClient.ReadExact(var ABuffer: TBytes; ACount: Integer);
var
  Offset: Integer;
  Got: Integer;
  Chunk: TBytes;
begin
  { Reads exactly ACount bytes. TSocket.Receive blocks until it has the
    requested amount, but a short read can still happen on a dying
    connection, so the loop is defensive. }
  SetLength(ABuffer, ACount);
  Offset := 0;
  while Offset < ACount do
  begin
    SetLength(Chunk, ACount - Offset);
    try
      Got := FSocket.Receive(Chunk, ACount - Offset, []);
    except
      on E: ESocketError do
        raise EOpenRGBTimeoutError.CreateFmt(
          'Timeout while receiving %d bytes from OpenRGB (%d received): %s',
          [ACount, Offset, E.Message]);
      on E: Exception do
        raise EOpenRGBConnectionError.CreateFmt(
          'Connection lost while receiving from OpenRGB (%d of %d bytes): %s',
          [Offset, ACount, E.Message]);
    end;
    if Got <= 0 then
      raise EOpenRGBConnectionError.CreateFmt(
        'OpenRGB closed the connection while receiving %d bytes (%d received).',
        [ACount, Offset]);
    Move(Chunk[0], ABuffer[Offset], Got);
    Inc(Offset, Got);
  end;
end;

{============================================================================*\
| TOpenRGBClient - packet layer                                              |
\*============================================================================}

procedure TOpenRGBClient.SendPacket(ADeviceID, APacketID: UInt32;
  const APayload: TBytes);
var
  Header: TOpenRGBHeader;
  HeaderBytes: TBytes;
  Packet: TBytes;
begin
  Header := TOpenRGBHeader.Create(ADeviceID, APacketID, UInt32(Length(APayload)));
  HeaderBytes := Header.ToBytes;
  SetLength(Packet, OPENRGB_HEADER_SIZE + Length(APayload));
  Move(HeaderBytes[0], Packet[0], OPENRGB_HEADER_SIZE);
  if Length(APayload) > 0 then
    Move(APayload[0], Packet[OPENRGB_HEADER_SIZE], Length(APayload));
  SendAll(Packet);
  Inc(FPacketsSent);
end;

class function TOpenRGBClient.PacketIsExpected(const AExpected: array of UInt32;
  APacketID: UInt32): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 0 to Length(AExpected) - 1 do
    if AExpected[I] = APacketID then
      Exit(True);
end;

procedure TOpenRGBClient.ReceivePacket(out ADeviceID, APacketID: UInt32;
  out APayload: TBytes; const AExpected: array of UInt32);
var
  Header: TBytes;
  PayloadSize: UInt32;
  AckedPktID: UInt32;
  AckStatus: UInt32;
  AckReader: TOpenRGBBytesReader;
  Guard: Integer;
begin
  { Reads packets until one of the expected IDs arrives. Unsolicited packets
    (ACKs, server announcements, signal updates) are consumed on the way.
    The guard counter keeps a chatty or broken server from looping forever. }
  Guard := 0;
  while True do
  begin
    Inc(Guard);
    if Guard > 64 then
      raise EOpenRGBProtocolError.Create(
        'Received more than 64 packets without the expected response.');

    ReadExact(Header, OPENRGB_HEADER_SIZE);
    if (Header[0] <> Ord('O')) or (Header[1] <> Ord('R')) or
      (Header[2] <> Ord('G')) or (Header[3] <> Ord('B')) then
      raise EOpenRGBProtocolError.Create('Invalid packet magic received.');

    ADeviceID := UInt32(Header[4]) or (UInt32(Header[5]) shl 8) or
      (UInt32(Header[6]) shl 16) or (UInt32(Header[7]) shl 24);
    APacketID := UInt32(Header[8]) or (UInt32(Header[9]) shl 8) or
      (UInt32(Header[10]) shl 16) or (UInt32(Header[11]) shl 24);
    PayloadSize := UInt32(Header[12]) or (UInt32(Header[13]) shl 8) or
      (UInt32(Header[14]) shl 16) or (UInt32(Header[15]) shl 24);

    if PayloadSize > UInt32(OPENRGB_MAX_PAYLOAD_SIZE) then
      raise EOpenRGBProtocolError.CreateFmt(
        'Packet payload of %d bytes exceeds the OpenRGB limit.', [PayloadSize]);

    SetLength(APayload, Integer(PayloadSize));
    if PayloadSize > 0 then
      ReadExact(APayload, Integer(PayloadSize));

    Inc(FPacketsReceived);

    case APacketID of
      PKT_ACK:
        begin
          if Length(APayload) < 8 then
            raise EOpenRGBProtocolError.Create('ACK packet is too small.');
          AckReader := TOpenRGBBytesReader.Create(APayload);
          try
            AckedPktID := AckReader.ReadU32;
            AckStatus := AckReader.ReadU32;
          finally
            AckReader.Free;
          end;
          if AckStatus <> OPENRGB_STATUS_OK then
            raise EOpenRGBServerError.CreateFmt(
              'OpenRGB reported an error for packet %d (device %d): %s.',
              [AckedPktID, ADeviceID, OpenRGBStatusToString(AckStatus)]);
          if PacketIsExpected(AExpected, PKT_ACK) then
            Exit;
        end;

      PKT_SET_SERVER_NAME:
        begin
          FServerName := RawBytesToString(APayload);
          if PacketIsExpected(AExpected, PKT_SET_SERVER_NAME) then
            Exit;
        end;

      PKT_DEVICE_LIST_UPDATED:
        begin
          FDeviceListDirty := True;
          if PacketIsExpected(AExpected, PKT_DEVICE_LIST_UPDATED) then
            Exit;
        end;

    else
      { Controller replies, detection progress, signal updates and any future
        packet are returned when requested and consumed silently otherwise. }
      if PacketIsExpected(AExpected, APacketID) then
        Exit;
    end;
  end;
end;

procedure TOpenRGBClient.WaitAck;
var
  DevID, PktID: UInt32;
  Payload: TBytes;
begin
  { Only protocol 6+ servers acknowledge client packets. For older servers
    the command is fire-and-forget, matching the server behavior. }
  if (FProtocolVersion < 6) or (not FWaitForAck) then
    Exit;
  ReceivePacket(DevID, PktID, Payload, [PKT_ACK]);
end;

{============================================================================*\
| TOpenRGBClient - handshake                                                 |
\*============================================================================}

function TOpenRGBClient.RequestServerProtocolVersion: Integer;
var
  DevID, PktID: UInt32;
  Payload, Data: TBytes;
  Reader: TOpenRGBBytesReader;
begin
  Payload := UInt32ToBytes(UInt32(OPENRGB_CLIENT_PROTOCOL_VERSION));
  SendPacket(0, PKT_REQUEST_PROTOCOL_VERSION, Payload);
  try
    ReceivePacket(DevID, PktID, Data, [PKT_REQUEST_PROTOCOL_VERSION]);
    Reader := TOpenRGBBytesReader.Create(Data);
    try
      Result := Integer(Reader.ReadU32);
    finally
      Reader.Free;
    end;
  except
    on E: EOpenRGBTimeoutError do
      { Version 0 servers do not answer packet 40; the OpenRGB SDK
        documentation tells clients to assume protocol 0 in that case. }
      Result := 0;
  end;
end;

procedure TOpenRGBClient.SendClientName;
var
  DevID, PktID: UInt32;
  Payload: TBytes;
begin
  { SET_CLIENT_NAME carries the null terminated UTF-8 name without a length
    prefix (verified against ProcessRequest_ClientString in NetworkServer.cpp). }
  Payload := TEncoding.UTF8.GetBytes(FClientName + #0);
  SendPacket(0, PKT_SET_CLIENT_NAME, Payload);
  if FProtocolVersion >= 6 then
    ReceivePacket(DevID, PktID, Payload, [PKT_ACK]);
end;

procedure TOpenRGBClient.Connect;
begin
  if FConnected then
    raise EOpenRGBError.Create(SOpenRGBAlreadyConnected);
  if FHost.Trim.IsEmpty then
    raise EOpenRGBError.Create('Host must not be empty.');

  FDeviceListDirty := False;
  FServerName := '';
  FServerProtocolVersion := 0;
  FProtocolVersion := 0;
  FPacketsSent := 0;
  FPacketsReceived := 0;

  FSocket := TSocket.Create(TSocketType.TCP);
  try
    FSocket.ReceiveTimeout := FTimeoutMs;
    { TSocket.Connect(host, service, proxy, proxyport): with no proxy host the
      RTL uses the last argument as the target port and resolves the host by
      name. Service name stays empty because we pass a numeric port directly. }
    FSocket.Connect(FHost, '', '', FPort);
  except
    on E: Exception do
    begin
      FreeAndNil(FSocket);
      raise EOpenRGBConnectionError.CreateFmt(
        'Could not connect to OpenRGB at %s:%d (%s). ' +
        'Is the OpenRGB SDK server running with "Enable SDK Server" checked?',
        [FHost, FPort, E.Message]);
    end;
  end;

  try
    FServerProtocolVersion := RequestServerProtocolVersion;
    if FServerProtocolVersion > OPENRGB_CLIENT_PROTOCOL_VERSION then
      FProtocolVersion := OPENRGB_CLIENT_PROTOCOL_VERSION
    else
      FProtocolVersion := FServerProtocolVersion;
    SendClientName;
    FConnected := True;
  except
    FreeAndNil(FSocket);
    FConnected := False;
    raise;
  end;
end;

procedure TOpenRGBClient.Connect(const AHost: string; APort: Word);
begin
  SetHost(AHost);
  SetPort(APort);
  Connect;
end;

procedure TOpenRGBClient.Disconnect;
begin
  { Closes the connection and drops the cached device list, matching the
    documented behavior - device objects owned by a previous GetAllDevices
    call are no longer usable once the server is gone. }
  FConnected := False;
  FreeAndNil(FSocket);
  FProtocolVersion := 0;
  FServerProtocolVersion := 0;
  FServerName := '';
  FDeviceListDirty := False;
  FDevices.Clear;
end;

{============================================================================*\
| TOpenRGBClient - controller description parsing                            |
\*============================================================================}

function TOpenRGBClient.ParseMatrix(AReader: TOpenRGBBytesReader): TOpenRGBMatrix;
var
  H, W, I: Integer;
  CellCount: Int64;
  Map: TArray<Integer>;
begin
  H := Integer(AReader.ReadU32);
  W := Integer(AReader.ReadU32);
  CellCount := Int64(H) * Int64(W);
  { The payload is capped at OPENRGB_MAX_PAYLOAD_SIZE, so a plausible matrix
    can never exceed a quarter of that in entries. Smaller limits catch
    garbage dimensions before SetLength. }
  if (H < 0) or (W < 0) or (CellCount > OPENRGB_MAX_PAYLOAD_SIZE div 4) then
    raise EOpenRGBProtocolError.CreateFmt(
      'Implausible matrix dimensions received: %d x %d.', [H, W]);
  SetLength(Map, CellCount);
  for I := 0 to CellCount - 1 do
    Map[I] := Integer(AReader.ReadU32);
  Result := TOpenRGBMatrix.Create(H, W, Map);
end;

procedure TOpenRGBClient.ParseModeBlock(AReader: TOpenRGBBytesReader;
  AProtocolVersion: Integer; AMode: TOpenRGBMode);
begin
  { Byte order verified against RGBController::GetModeDescriptionData
    (RGBController.cpp) and SetModeDescription (its mirror parser). }
  AMode.Name := AReader.ReadString;
  if AProtocolVersion < 6 then
    AMode.Value := AReader.ReadI32;
  AMode.Flags := AReader.ReadU32;
  AMode.SpeedMin := AReader.ReadU32;
  AMode.SpeedMax := AReader.ReadU32;
  if AProtocolVersion >= 3 then
  begin
    AMode.BrightnessMin := AReader.ReadU32;
    AMode.BrightnessMax := AReader.ReadU32;
  end;
  AMode.ColorsMin := AReader.ReadU32;
  AMode.ColorsMax := AReader.ReadU32;
  AMode.Speed := AReader.ReadU32;
  if AProtocolVersion >= 3 then
    AMode.Brightness := AReader.ReadU32;
  AMode.Direction := AReader.ReadU32;
  AMode.ColorMode := AReader.ReadU32;
  AMode.Colors := AReader.ReadColors(AReader.ReadU16);
end;

procedure TOpenRGBClient.ParseZoneBlock(AReader: TOpenRGBBytesReader;
  AProtocolVersion: Integer; AZone: TOpenRGBZone);
var
  MatrixLen: Integer;
  SegCount, SegMatrixLen: Integer;
  ModeCount, I: Integer;
  Segment: TOpenRGBSegment;
  Mode: TOpenRGBMode;
begin
  AZone.Name := AReader.ReadString;
  AZone.ZoneTypeIndex := AReader.ReadI32;
  AZone.LedsMin := Integer(AReader.ReadU32);
  AZone.LedsMax := Integer(AReader.ReadU32);
  AZone.LedCount := Integer(AReader.ReadU32);

  MatrixLen := AReader.ReadU16;
  if MatrixLen > 0 then
    AZone.Matrix := ParseMatrix(AReader);

  if AProtocolVersion >= 4 then
  begin
    SegCount := AReader.ReadU16;
    for I := 0 to SegCount - 1 do
    begin
      Segment := TOpenRGBSegment.Create;
      try
        Segment.Name := AReader.ReadString;
        Segment.TypeIndex := AReader.ReadI32;
        Segment.StartIndex := Integer(AReader.ReadU32);
        Segment.LedCount := Integer(AReader.ReadU32);
        if AProtocolVersion >= 6 then
        begin
          SegMatrixLen := AReader.ReadU16;
          if SegMatrixLen > 0 then
            Segment.Matrix := ParseMatrix(AReader);
          Segment.Flags := AReader.ReadU32;
        end;
        AZone.Segments.Add(Segment);
      except
        Segment.Free;
        raise;
      end;
    end;
  end;

  if AProtocolVersion >= 5 then
    AZone.Flags := AReader.ReadU32;

  if AProtocolVersion >= 6 then
  begin
    AZone.ActiveMode := AReader.ReadI32;
    ModeCount := AReader.ReadU16;
    for I := 0 to ModeCount - 1 do
    begin
      Mode := TOpenRGBMode.Create;
      try
        Mode.Index := I;
        ParseModeBlock(AReader, AProtocolVersion, Mode);
        AZone.Modes.Add(Mode);
      except
        Mode.Free;
        raise;
      end;
    end;
    AZone.DisplayName := AReader.ReadString;
  end;
end;

procedure TOpenRGBClient.ParseDeviceData(const AData: TBytes;
  AProtocolVersion: Integer; ADeviceID: UInt32);
var
  Reader: TOpenRGBBytesReader;
  Device: TOpenRGBDevice;
  DataSize: UInt32;
  ModeCount, ZoneCount, LedCount, ColorCount, NameCount, I: Integer;
  Zone: TOpenRGBZone;
  Mode: TOpenRGBMode;
  LED: TOpenRGBLED;
  StartIndex: Integer;
begin
  Reader := TOpenRGBBytesReader.Create(AData);
  try
    { The controller data block starts with its own total size, which counts
      the four bytes of the size field itself (verified against
      SendReply_ControllerData in NetworkServer.cpp and the official client). }
    DataSize := Reader.ReadU32;
    if DataSize <> UInt32(Length(AData)) then
      raise EOpenRGBProtocolError.CreateFmt(
        'Device data size mismatch (block claims %d, packet carries %d).',
        [DataSize, Length(AData)]);

    Device := TOpenRGBDevice.Create;
    try
      Device.DeviceID := ADeviceID;
      Device.DeviceTypeIndex := Reader.ReadI32;
      Device.Name := Reader.ReadString;
      if AProtocolVersion >= 1 then
        Device.Vendor := Reader.ReadString;
      Device.Description := Reader.ReadString;
      Device.Version := Reader.ReadString;
      Device.Serial := Reader.ReadString;
      Device.Location := Reader.ReadString;

      ModeCount := Reader.ReadU16;
      Device.ActiveMode := Reader.ReadI32;
      for I := 0 to ModeCount - 1 do
      begin
        Mode := TOpenRGBMode.Create;
        try
          Mode.Index := I;
          ParseModeBlock(Reader, AProtocolVersion, Mode);
          Device.Modes.Add(Mode);
        except
          Mode.Free;
          raise;
        end;
      end;

      ZoneCount := Reader.ReadU16;
      StartIndex := 0;
      for I := 0 to ZoneCount - 1 do
      begin
        Zone := TOpenRGBZone.Create;
        try
          ParseZoneBlock(Reader, AProtocolVersion, Zone);
          Zone.StartIndex := StartIndex;
          Inc(StartIndex, Zone.LedCount);
          Device.Zones.Add(Zone);
        except
          Zone.Free;
          raise;
        end;
      end;

      LedCount := Reader.ReadU16;
      for I := 0 to LedCount - 1 do
      begin
        LED := TOpenRGBLED.Create;
        try
          LED.Name := Reader.ReadString;
          if AProtocolVersion < 6 then
            LED.Value := Reader.ReadU32;
          Device.LEDs.Add(LED);
        except
          LED.Free;
          raise;
        end;
      end;

      ColorCount := Reader.ReadU16;
      Device.Colors := Reader.ReadColors(ColorCount);

      if AProtocolVersion >= 5 then
      begin
        NameCount := Reader.ReadU16;
        for I := 0 to NameCount - 1 do
        begin
          if I < Device.LEDs.Count then
            Device.LEDs[I].DisplayName := Reader.ReadString
          else
            Reader.ReadString;
        end;
        Device.Flags := Reader.ReadU32;
      end;

      if AProtocolVersion >= 6 then
      begin
        Device.DisplayName := Reader.ReadString;
        Device.Configuration := Reader.ReadSizedString;
      end;

      if Reader.Remaining <> 0 then
        raise EOpenRGBProtocolError.CreateFmt(
          '%d trailing bytes in the device data block.', [Reader.Remaining]);

      FDevices.Add(Device);
    except
      Device.Free;
      raise;
    end;
  finally
    Reader.Free;
  end;
end;

{============================================================================*\
| TOpenRGBClient - device list                                               |
\*============================================================================}

function TOpenRGBClient.GetAllDevices: Integer;
var
  DevID, PktID: UInt32;
  Data, Payload: TBytes;
  Reader: TOpenRGBBytesReader;
  Count, I: Integer;
  IDs: TArray<UInt32>;
begin
  CheckConnected;

  FDeviceListDirty := False;
  FDevices.Clear;

  SendPacket(0, PKT_REQUEST_CONTROLLER_COUNT, nil);
  ReceivePacket(DevID, PktID, Data, [PKT_REQUEST_CONTROLLER_COUNT]);

  Reader := TOpenRGBBytesReader.Create(Data);
  try
    Count := Integer(Reader.ReadU32);
    if (Count < 0) or (Count > 4096) then
      raise EOpenRGBProtocolError.CreateFmt(
        'Implausible controller count received: %d.', [Count]);
    SetLength(IDs, Count);
    if FProtocolVersion >= 6 then
    begin
      { Protocol 6+ servers answer with the count plus a list of unique
        32-bit device IDs that must be used as pkt_dev_id afterwards. }
      for I := 0 to Count - 1 do
        IDs[I] := Reader.ReadU32;
    end
    else
    begin
      for I := 0 to Count - 1 do
        IDs[I] := UInt32(I);
    end;
  finally
    Reader.Free;
  end;

  for I := 0 to Count - 1 do
  begin
    { Protocol 1+ requests carry the negotiated protocol version; protocol 0
      requests have an empty payload. }
    if FProtocolVersion > 0 then
      Payload := UInt32ToBytes(UInt32(FProtocolVersion))
    else
      Payload := nil;
    SendPacket(IDs[I], PKT_REQUEST_CONTROLLER_DATA, Payload);
    ReceivePacket(DevID, PktID, Data, [PKT_REQUEST_CONTROLLER_DATA]);
    ParseDeviceData(Data, FProtocolVersion, DevID);
  end;

  Result := FDevices.Count;
end;

{============================================================================*\
| TOpenRGBClient - commands                                                  |
\*============================================================================}

procedure TOpenRGBClient.CheckDevice(ADevice: TOpenRGBDevice);
begin
  if ADevice = nil then
    raise EOpenRGBError.Create(SOpenRGBNoDevice);
end;

function TOpenRGBClient.RequireDeviceByIndex(
  ADeviceIndex: Integer): TOpenRGBDevice;
begin
  CheckConnected;
  if (ADeviceIndex < 0) or (ADeviceIndex >= FDevices.Count) then
    raise EOpenRGBError.CreateFmt(SOpenRGBBadDeviceIndex,
      [ADeviceIndex, FDevices.Count]);
  Result := FDevices[ADeviceIndex];
end;

procedure TOpenRGBClient.ActivateMode(ADevice: TOpenRGBDevice; AModeIndex: Integer);
begin
  { Activating a hardware mode is defined as pushing the mode's full data
    block back with UPDATEMODE - there is no "activate by index" packet. The
    block parsed during GetAllDevices is sent unchanged, so the device
    switches to that mode with its current settings. }
  UpdateMode(ADevice, AModeIndex);
end;

procedure TOpenRGBClient.SetDeviceColors(ADevice: TOpenRGBDevice;
  const AColors: array of TOpenRGBColor);
var
  Builder: TOpenRGBBytesBuilder;
  I: Integer;
begin
  CheckConnected;
  CheckDevice(ADevice);
  if Length(AColors) <> ADevice.LedCount then
    raise EOpenRGBError.CreateFmt(SOpenRGBBadColorCount,
      [ADevice.LedCount, Length(AColors)]);
  if Length(AColors) > High(Word) then
    raise EOpenRGBError.Create('UpdateLEDs supports at most 65535 LEDs.');

  Builder := TOpenRGBBytesBuilder.Create;
  try
    { data_size counts the four bytes of the data_size field itself - this
      matches ProcessRequest_RGBController_UpdateLEDs in NetworkServer.cpp,
      which rejects any other value for protocol 5+ clients. }
    Builder.PutU32(UInt32(4 + 2 + 4 * Length(AColors)));
    Builder.PutU16(UInt16(Length(AColors)));
    for I := 0 to Length(AColors) - 1 do
      Builder.PutColor(AColors[I]);
    SendPacket(ADevice.DeviceID, PKT_RGBCONTROLLER_UPDATELEDS, Builder.ToBytes);
    WaitAck;
  finally
    Builder.Free;
  end;
end;

procedure TOpenRGBClient.SetDeviceColor(ADevice: TOpenRGBDevice;
  const AColor: TOpenRGBColor);
var
  Colors: TArray<TOpenRGBColor>;
  I: Integer;
begin
  CheckDevice(ADevice);
  SetLength(Colors, ADevice.LedCount);
  for I := 0 to Length(Colors) - 1 do
    Colors[I] := AColor;
  SetDeviceColors(ADevice, Colors);
end;

procedure TOpenRGBClient.SetZoneColors(ADevice: TOpenRGBDevice;
  AZoneIndex: Integer; const AColors: array of TOpenRGBColor);
var
  Builder: TOpenRGBBytesBuilder;
  Zone: TOpenRGBZone;
  I: Integer;
begin
  CheckConnected;
  CheckDevice(ADevice);
  if (AZoneIndex < 0) or (AZoneIndex >= ADevice.Zones.Count) then
    raise EOpenRGBError.CreateFmt(SOpenRGBBadZoneIndex,
      [AZoneIndex, ADevice.Zones.Count]);
  Zone := ADevice.Zones[AZoneIndex];
  if Length(AColors) <> Zone.LedCount then
    raise EOpenRGBError.CreateFmt(SOpenRGBBadZoneColorCount,
      [Zone.LedCount, Length(AColors)]);

  Builder := TOpenRGBBytesBuilder.Create;
  try
    Builder.PutU32(UInt32(4 + 4 + 2 + 4 * Length(AColors)));
    Builder.PutU32(UInt32(AZoneIndex));
    Builder.PutU16(UInt16(Length(AColors)));
    for I := 0 to Length(AColors) - 1 do
      Builder.PutColor(AColors[I]);
    SendPacket(ADevice.DeviceID, PKT_RGBCONTROLLER_UPDATEZONELEDS, Builder.ToBytes);
    WaitAck;
  finally
    Builder.Free;
  end;
end;

procedure TOpenRGBClient.SetSingleLED(ADevice: TOpenRGBDevice;
  ALedIndex: Integer; const AColor: TOpenRGBColor);
var
  Builder: TOpenRGBBytesBuilder;
begin
  CheckConnected;
  CheckDevice(ADevice);
  if (ALedIndex < 0) or (ALedIndex >= ADevice.LedCount) then
    raise EOpenRGBError.CreateFmt(SOpenRGBBadLedIndex,
      [ALedIndex, ADevice.LedCount]);

  { Fixed 8 byte payload without a data_size field: LED index followed by
    the color. Verified against ProcessRequest_RGBController_UpdateSingleLED,
    which rejects any other payload size. }
  Builder := TOpenRGBBytesBuilder.Create;
  try
    Builder.PutU32(UInt32(ALedIndex));
    Builder.PutColor(AColor);
    SendPacket(ADevice.DeviceID, PKT_RGBCONTROLLER_UPDATESINGLELED, Builder.ToBytes);
    WaitAck;
  finally
    Builder.Free;
  end;
end;

procedure TOpenRGBClient.SetCustomMode(ADevice: TOpenRGBDevice);
begin
  CheckConnected;
  CheckDevice(ADevice);
  { SETCUSTOMMODE carries no payload. }
  SendPacket(ADevice.DeviceID, PKT_RGBCONTROLLER_SETCUSTOMMODE, nil);
  WaitAck;
end;

{ Index based convenience overloads: resolve the device in Devices, then
  delegate to the object based methods above. }

procedure TOpenRGBClient.SetDeviceColor(ADeviceIndex: Integer;
  const AColor: TOpenRGBColor);
begin
  SetDeviceColor(RequireDeviceByIndex(ADeviceIndex), AColor);
end;

procedure TOpenRGBClient.SetDeviceColors(ADeviceIndex: Integer;
  const AColors: array of TOpenRGBColor);
begin
  SetDeviceColors(RequireDeviceByIndex(ADeviceIndex), AColors);
end;

procedure TOpenRGBClient.SetZoneColors(ADeviceIndex, AZoneIndex: Integer;
  const AColors: array of TOpenRGBColor);
begin
  SetZoneColors(RequireDeviceByIndex(ADeviceIndex), AZoneIndex, AColors);
end;

procedure TOpenRGBClient.SetSingleLED(ADeviceIndex, ALedIndex: Integer;
  const AColor: TOpenRGBColor);
begin
  SetSingleLED(RequireDeviceByIndex(ADeviceIndex), ALedIndex, AColor);
end;

procedure TOpenRGBClient.SetCustomMode(ADeviceIndex: Integer);
begin
  SetCustomMode(RequireDeviceByIndex(ADeviceIndex));
end;

procedure TOpenRGBClient.ActivateMode(ADeviceIndex, AModeIndex: Integer);
begin
  ActivateMode(RequireDeviceByIndex(ADeviceIndex), AModeIndex);
end;

procedure TOpenRGBClient.WriteModeBlock(ABuilder: TOpenRGBBytesBuilder;
  AProtocolVersion: Integer; AMode: TOpenRGBMode);
var
  I: Integer;
begin
  { Mirrors GetModeDescriptionData: the UPDATEMODE/SAVEMODE payload embeds
    exactly the same mode block the server would serialize. }
  ABuilder.PutString(AMode.Name);
  if AProtocolVersion < 6 then
    ABuilder.PutU32(UInt32(AMode.Value));
  ABuilder.PutU32(AMode.Flags);
  ABuilder.PutU32(AMode.SpeedMin);
  ABuilder.PutU32(AMode.SpeedMax);
  if AProtocolVersion >= 3 then
  begin
    ABuilder.PutU32(AMode.BrightnessMin);
    ABuilder.PutU32(AMode.BrightnessMax);
  end;
  ABuilder.PutU32(AMode.ColorsMin);
  ABuilder.PutU32(AMode.ColorsMax);
  ABuilder.PutU32(AMode.Speed);
  if AProtocolVersion >= 3 then
    ABuilder.PutU32(AMode.Brightness);
  ABuilder.PutU32(AMode.Direction);
  ABuilder.PutU32(AMode.ColorMode);
  ABuilder.PutU16(UInt16(Length(AMode.Colors)));
  for I := 0 to Length(AMode.Colors) - 1 do
    ABuilder.PutColor(AMode.Colors[I]);
end;

procedure TOpenRGBClient.UpdateMode(ADevice: TOpenRGBDevice; AModeIndex: Integer);
var
  Builder: TOpenRGBBytesBuilder;
  Mode: TOpenRGBMode;
begin
  CheckConnected;
  CheckDevice(ADevice);
  if (AModeIndex < 0) or (AModeIndex >= ADevice.Modes.Count) then
    raise EOpenRGBError.CreateFmt(SOpenRGBBadModeIndex,
      [AModeIndex, ADevice.Modes.Count]);
  Mode := ADevice.Modes[AModeIndex];

  Builder := TOpenRGBBytesBuilder.Create;
  try
    Builder.PutU32(0); { data_size placeholder, patched below }
    Builder.PutU32(UInt32(AModeIndex));
    WriteModeBlock(Builder, FProtocolVersion, Mode);
    Builder.PatchU32(0, UInt32(Builder.Size));
    SendPacket(ADevice.DeviceID, PKT_RGBCONTROLLER_UPDATEMODE, Builder.ToBytes);
    WaitAck;
  finally
    Builder.Free;
  end;
end;

procedure TOpenRGBClient.SaveMode(ADevice: TOpenRGBDevice; AModeIndex: Integer);
var
  Builder: TOpenRGBBytesBuilder;
  Mode: TOpenRGBMode;
begin
  CheckConnected;
  CheckDevice(ADevice);
  if (AModeIndex < 0) or (AModeIndex >= ADevice.Modes.Count) then
    raise EOpenRGBError.CreateFmt(SOpenRGBBadModeIndex,
      [AModeIndex, ADevice.Modes.Count]);
  Mode := ADevice.Modes[AModeIndex];

  Builder := TOpenRGBBytesBuilder.Create;
  try
    Builder.PutU32(0);
    Builder.PutU32(UInt32(AModeIndex));
    WriteModeBlock(Builder, FProtocolVersion, Mode);
    Builder.PatchU32(0, UInt32(Builder.Size));
    SendPacket(ADevice.DeviceID, PKT_RGBCONTROLLER_SAVEMODE, Builder.ToBytes);
    WaitAck;
  finally
    Builder.Free;
  end;
end;

procedure TOpenRGBClient.ResizeZone(ADevice: TOpenRGBDevice;
  AZoneIndex, ANewSize: Integer);
var
  Builder: TOpenRGBBytesBuilder;
begin
  CheckConnected;
  CheckDevice(ADevice);
  if (AZoneIndex < 0) or (AZoneIndex >= ADevice.Zones.Count) then
    raise EOpenRGBError.CreateFmt(SOpenRGBBadZoneIndex,
      [AZoneIndex, ADevice.Zones.Count]);

  { Fixed 8 byte payload without a data_size field: zone index and new size,
    both 32-bit integers (ProcessRequest_RGBController_ResizeZone rejects
    any other payload size). }
  Builder := TOpenRGBBytesBuilder.Create;
  try
    Builder.PutU32(UInt32(AZoneIndex));
    Builder.PutU32(UInt32(ANewSize));
    SendPacket(ADevice.DeviceID, PKT_RGBCONTROLLER_RESIZEZONE, Builder.ToBytes);
    WaitAck;
  finally
    Builder.Free;
  end;
end;

procedure TOpenRGBClient.RequestRescanDevices;
begin
  CheckConnected;
  SendPacket(0, PKT_REQUEST_RESCAN_DEVICES, nil);
  WaitAck;
end;

end.
