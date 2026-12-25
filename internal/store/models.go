package store

import (
	"time"

	"github.com/human-agent65535/modemdeck/internal/textsearch"
)

const (
	DefaultQueryLimit           = 50
	MaxQueryLimit               = 200
	MaxContactDisplayNameLength = 200
	MaxContactNotesLength       = 4000
	MaxContactPhoneLabelLength  = 50
	MaxContactPhoneNumberLength = 64
	MaxContactPhones            = 50
	MaxContactAvatarBytes       = 256 << 10
	MaxContactAvatarDataLength  = ((MaxContactAvatarBytes + 2) / 3 * 4) + 64
)

type ContactQuery struct {
	Search    string
	Limit     int
	After     *ContactCursor
	Lookahead bool
}

type ContactCursor struct {
	DisplayName string
	ID          string
}

type Contact struct {
	ID              string         `json:"id"`
	OwnerUserID     string         `json:"owner_user_id,omitempty"`
	DisplayName     string         `json:"display_name"`
	Avatar          string         `json:"avatar"`
	Notes           string         `json:"notes"`
	PreferredLineID string         `json:"preferred_line_id"`
	Favorite        bool           `json:"favorite"`
	Revision        int64          `json:"revision"`
	CreatedAt       string         `json:"created_at"`
	UpdatedAt       string         `json:"updated_at"`
	Phones          []ContactPhone `json:"phones"`
}

type ContactPhone struct {
	ID             string `json:"id"`
	Label          string `json:"label"`
	OriginalNumber string `json:"original_number"`
	CanonicalE164  string `json:"canonical_e164"`
	Region         string `json:"region"`
	Primary        bool   `json:"primary"`
}

type ContactInput struct {
	DisplayName     string              `json:"display_name"`
	Avatar          string              `json:"avatar"`
	Notes           string              `json:"notes"`
	PreferredLineID string              `json:"preferred_line_id"`
	Favorite        bool                `json:"favorite"`
	Revision        int64               `json:"revision"`
	Phones          []ContactPhoneInput `json:"phones"`
}

type ContactPhoneInput struct {
	ID      string `json:"id"`
	Label   string `json:"label"`
	Number  string `json:"number"`
	Region  string `json:"region,omitempty"`
	Primary bool   `json:"primary"`
}

type ContactRevision struct {
	ID       string `json:"id"`
	Revision int64  `json:"revision"`
}

type ThreadQuery struct {
	Search    string
	Limit     int
	After     *ThreadCursor
	Lookahead bool
}

type ThreadCursor struct {
	LastTimestamp string
	LastMessageID int64
	LineID        string
	Peer          string
}

type MessageThread struct {
	Key                  string                `json:"key"`
	IMSI                 string                `json:"imsi"`
	ICCID                string                `json:"iccid"`
	LocalPhone           string                `json:"local_phone"`
	LineID               string                `json:"line_id"`
	Peer                 string                `json:"peer"`
	ContactID            string                `json:"contact_id"`
	ContactName          string                `json:"contact_name"`
	LastMessageID        int64                 `json:"last_message_id"`
	LastTimestamp        string                `json:"last_timestamp"`
	LastContent          string                `json:"last_content"`
	LastType             int64                 `json:"last_type"`
	LastDeliveryStatus   MessageDeliveryStatus `json:"last_delivery_status"`
	UnreadCount          int64                 `json:"unread_count"`
	FirstUnreadMessageID int64                 `json:"first_unread_message_id,omitempty"`
	MarkedUnread         bool                  `json:"marked_unread"`
	Favorite             bool                  `json:"favorite"`
	SortTimestamp        string                `json:"-"`
}

type MessageUnreadSummary struct {
	BadgeCount         int64 `json:"badge_count"`
	UnreadMessageCount int64 `json:"unread_message_count"`
	UnreadThreadCount  int64 `json:"unread_thread_count"`
}

type MessageQuery struct {
	LineID        string
	Peer          string
	LineIDs       []string
	Limit         int
	Chronological bool
	After         *MessageCursor
	Lookahead     bool
	// Through asks for everything from the message with this ID to the newest,
	// whatever Limit says.
	Through int64
}

type MessageCursor struct {
	Timestamp string
	ID        int64
}

type MessageThreadIdentity struct {
	LineID           string
	Peer             string
	ThroughMessageID int64
}

type MessageThreadAction string

const (
	MessageThreadMarkRead   MessageThreadAction = "read"
	MessageThreadMarkUnread MessageThreadAction = "unread"
	MessageThreadFavorite   MessageThreadAction = "favorite"
	MessageThreadUnfavorite MessageThreadAction = "unfavorite"
	MessageThreadDelete     MessageThreadAction = "delete"
)

type MessageDeliveryStatus string

const (
	MessageDeliveryUnknown   MessageDeliveryStatus = ""
	MessageDeliverySubmitted MessageDeliveryStatus = "submitted"
	MessageDeliveryDelivered MessageDeliveryStatus = "delivered"
	MessageDeliveryFailed    MessageDeliveryStatus = "failed"
)

type Message struct {
	ID                      int64                 `json:"id"`
	RequestID               string                `json:"request_id"`
	LineID                  string                `json:"line_id"`
	EndpointLineID          string                `json:"endpoint_line_id"`
	EndpointMessageID       string                `json:"endpoint_message_id"`
	IMSI                    string                `json:"imsi"`
	ICCID                   string                `json:"iccid"`
	Peer                    string                `json:"peer"`
	ReportedPeer            string                `json:"reported_peer"`
	Direction               string                `json:"direction"`
	LocalPhone              string                `json:"local_phone"`
	Sender                  string                `json:"sender"`
	Recipient               string                `json:"recipient"`
	Content                 string                `json:"content"`
	Type                    int64                 `json:"type"`
	Status                  int64                 `json:"status"`
	State                   string                `json:"state"`
	DeliveryStatus          MessageDeliveryStatus `json:"delivery_status"`
	FailureCode             string                `json:"failure_code"`
	Revision                int64                 `json:"revision"`
	Timestamp               string                `json:"timestamp"`
	CreatedAt               string                `json:"created_at"`
	SortTimestamp           string                `json:"-"`
	MessageReference        *int64                `json:"-"`
	DeliveryReportRequested bool                  `json:"-"`
	DeliveryReportTrackable bool                  `json:"-"`
	DeliveryReportCode      *int64                `json:"-"`
}

// FoundMessage is a message that a search found, with the contact its peer
// belongs to and the place that matched.
type FoundMessage struct {
	Message
	ContactID   string
	ContactName string
	Match       textsearch.Excerpt
}

type CallKind string

const (
	CallKindAll      CallKind = "all"
	CallKindIncoming CallKind = "incoming"
	CallKindOutgoing CallKind = "outgoing"
	CallKindMissed   CallKind = "missed"
)

type CallQuery struct {
	Kind      CallKind
	Search    string
	Limit     int
	After     *CallCursor
	Lookahead bool
}

type CallCursor struct {
	EndedAt string
	ID      string
}

type Call struct {
	ID                   string  `json:"id"`
	RequestID            string  `json:"request_id"`
	LineID               string  `json:"line_id"`
	EndpointLineID       string  `json:"endpoint_line_id"`
	LocalPhone           string  `json:"local_phone"`
	LineIMSI             string  `json:"line_imsi"`
	LineICCID            string  `json:"line_iccid"`
	Direction            string  `json:"direction"`
	RemoteNumber         string  `json:"remote_number"`
	ReportedRemoteNumber string  `json:"reported_remote_number"`
	ContactID            string  `json:"contact_id"`
	ContactName          string  `json:"contact_name"`
	EndpointID           string  `json:"endpoint_id"`
	EndpointCallID       string  `json:"endpoint_call_id"`
	Phase                string  `json:"phase"`
	Revision             int64   `json:"revision"`
	CreatedAt            string  `json:"created_at"`
	StartedAt            string  `json:"started_at"`
	UpdatedAt            string  `json:"updated_at"`
	ActiveAt             *string `json:"active_at"`
	EndedAt              string  `json:"ended_at"`
	EndReason            string  `json:"end_reason"`
	FailureCode          string  `json:"failure_code"`
	Bearer               string  `json:"bearer"`
	StateReason          string  `json:"state_reason"`
	StateReasonCode      int64   `json:"state_reason_code"`
	Multiparty           bool    `json:"multiparty"`
	AudioPort            string  `json:"audio_port"`
	AudioEncoding        string  `json:"audio_encoding"`
	AudioResolution      string  `json:"audio_resolution"`
	AudioRate            uint32  `json:"audio_rate"`
	MediaAvailable       bool    `json:"media_available"`
	DurationSeconds      int64   `json:"duration_seconds"`
	Missed               bool    `json:"missed"`
	// DoNotDisturb is true when the do-not-disturb policy screened this incoming
	// call on arrival: nobody was rung, and the line rejected it if it could.
	DoNotDisturb bool `json:"do_not_disturb"`
	// HasRecordings is true while at least one recording of the call is kept.
	HasRecordings bool   `json:"has_recordings"`
	Read          bool   `json:"read"`
	Favorite      bool   `json:"favorite"`
	SortEndedAt   string `json:"-"`
}

type Device struct {
	IMEI          string   `json:"imei"`
	EndpointID    string   `json:"endpoint_id"`
	Name          string   `json:"name"`
	Model         string   `json:"model"`
	Firmware      string   `json:"firmware"`
	Port          string   `json:"port"`
	PublicIP      string   `json:"public_ip"`
	PrivateIP     string   `json:"private_ip"`
	PublicIPv6    string   `json:"public_ipv6"`
	PrivateIPv6   string   `json:"private_ipv6"`
	CurrentICCID  string   `json:"current_iccid"`
	SIMInserted   bool     `json:"sim_inserted"`
	SignalQuality *uint32  `json:"signal_quality,omitempty"`
	SignalDBM     *int64   `json:"signal_dbm"`
	SignalRSRQ    *int64   `json:"signal_rsrq"`
	SignalRSRP    *int64   `json:"signal_rsrp"`
	LastSeen      string   `json:"last_seen"`
	Present       bool     `json:"present"`
	CreatedAt     string   `json:"created_at"`
	UpdatedAt     string   `json:"updated_at"`
	SIM           *SIMCard `json:"sim,omitempty"`
}

type DeviceInput struct {
	IMEI string `json:"imei"`
	Name string `json:"name"`
}

type SIMCard struct {
	ICCID                  string `json:"iccid"`
	LineID                 string `json:"line_id"`
	IMSI                   string `json:"imsi"`
	PhoneNumber            string `json:"phone_number"`
	Operator               string `json:"operator"`
	HomeOperatorCode       string `json:"home_operator_code"`
	HomeOperatorName       string `json:"home_operator_name"`
	HomeCountryISO         string `json:"home_country_iso"`
	ServingOperatorCode    string `json:"serving_operator_code"`
	ServingOperatorName    string `json:"serving_operator_name"`
	ServingCountryISO      string `json:"serving_country_iso"`
	RegistrationStateKnown bool   `json:"registration_state_known"`
	RegistrationStateCode  uint32 `json:"registration_state_code"`
	RegistrationState      string `json:"registration_state"`
	Roaming                bool   `json:"roaming"`
	CurrentIMEI            string `json:"current_imei"`
	RegStatus              int64  `json:"reg_status"`
	RegStatusText          string `json:"reg_status_text"`
	LAC                    string `json:"lac"`
	CellID                 string `json:"cell_id"`
	APN                    string `json:"apn"`
	IMSStatus              int64  `json:"ims_status"`
	LastSeen               string `json:"last_seen"`
}

type LineSummary struct {
	ID                       string           `json:"id"`
	EndpointID               string           `json:"endpoint_id"`
	ICCID                    string           `json:"iccid"`
	LineLabel                string           `json:"line_label"`
	LineColor                LineColor        `json:"line_color"`
	IMSI                     string           `json:"imsi"`
	PhoneNumber              string           `json:"phone_number"`
	Operator                 string           `json:"operator"`
	HomeOperatorCode         string           `json:"home_operator_code"`
	HomeOperatorName         string           `json:"home_operator_name"`
	HomeCountryISO           string           `json:"home_country_iso"`
	ServingOperatorCode      string           `json:"serving_operator_code"`
	ServingOperatorName      string           `json:"serving_operator_name"`
	ServingCountryISO        string           `json:"serving_country_iso"`
	RegistrationStateKnown   bool             `json:"registration_state_known"`
	RegistrationStateCode    uint32           `json:"registration_state_code"`
	RegistrationState        string           `json:"registration_state"`
	Roaming                  bool             `json:"roaming"`
	EmergencyOnly            bool             `json:"emergency_only"`
	DeviceIMEI               string           `json:"device_imei"`
	DeviceName               string           `json:"device_name"`
	Model                    string           `json:"model"`
	Firmware                 string           `json:"firmware"`
	HardwareRevision         string           `json:"hardware_revision,omitempty"`
	PrimaryPort              string           `json:"primary_port,omitempty"`
	Ports                    []HardwarePort   `json:"ports,omitempty"`
	AccessTechnologies       *uint32          `json:"access_technologies,omitempty"`
	ServingRadio             *ServingRadio    `json:"serving_radio,omitempty"`
	State                    string           `json:"state"`
	FailureReason            string           `json:"failure_reason,omitempty"`
	FailureReasonCode        uint32           `json:"failure_reason_code,omitempty"`
	RadioDesiredEnabled      bool             `json:"radio_desired_enabled"`
	RadioDesiredEnabledKnown bool             `json:"radio_desired_enabled_known"`
	Signal                   *uint32          `json:"signal_quality,omitempty"`
	SignalSNR                *float64         `json:"signal_snr,omitempty"`
	Capabilities             LineCapabilities `json:"capabilities"`
}

type ServingRadio struct {
	AccessTechnology string  `json:"access_technology"`
	DuplexMode       string  `json:"duplex_mode,omitempty"`
	Band             string  `json:"band,omitempty"`
	Channel          *uint32 `json:"channel,omitempty"`
	ChannelType      string  `json:"channel_type,omitempty"`
	Source           string  `json:"source,omitempty"`
}

type HardwarePort struct {
	Name     string `json:"name"`
	Type     string `json:"type"`
	TypeCode uint32 `json:"type_code"`
}

type LineCapabilities struct {
	Modem       bool `json:"modem"`
	SIM         bool `json:"sim"`
	Voice       bool `json:"voice"`
	Messaging   bool `json:"messaging"`
	Dial        bool `json:"dial"`
	AnswerCall  bool `json:"answer_call"`
	HangupCall  bool `json:"hangup_call"`
	RejectCall  bool `json:"reject_call"`
	SendDTMF    bool `json:"send_dtmf"`
	SendMessage bool `json:"send_message"`
	Media       bool `json:"media"`
}

type ProxyInstanceRecord struct {
	ID                 string
	Name               string
	LineID             string
	Enabled            bool
	Mode               string
	ListenAddress      string
	ListenPort         uint16
	AuthEnabled        bool
	Username           string
	PasswordNonce      []byte
	PasswordCiphertext []byte
	Revision           int64
	AppliedRevision    int64
	DesiredDeleted     bool
	CreatedAt          string
	UpdatedAt          string
}

type ProxyApplyToken struct {
	ID             string
	Revision       int64
	DesiredDeleted bool
	// Withheld marks a proxy left out of the applied desired state, so the
	// Agent no longer runs it and it must not stay recorded as applied.
	Withheld bool
}

type NetworkSelectionPolicyRecord struct {
	LineID           string
	Mode             string
	OperatorCode     string
	Configured       bool
	Revision         int64
	AppliedRevision  int64
	AppliedBootEpoch string
	AppliedAt        string
	LastError        string
	CreatedAt        string
	UpdatedAt        string
}

type NetworkScopeKind string

const (
	NetworkScopeLine  NetworkScopeKind = "line"
	NetworkScopeProxy NetworkScopeKind = "proxy"
)

type NetworkCounterSample struct {
	ScopeKind       NetworkScopeKind
	ScopeID         string
	EndpointScopeID string
	Epoch           string
	RXBytes         uint64
	TXBytes         uint64
	ObservedAt      time.Time
	Location        *time.Location
}

type NetworkUsage struct {
	ScopeKind NetworkScopeKind `json:"scope_kind"`
	ScopeID   string           `json:"scope_id"`
	RXBytes   uint64           `json:"rx_bytes"`
	TXBytes   uint64           `json:"tx_bytes"`
}

type HardwareSnapshot struct {
	BootEpoch       string
	Revision        string
	ObservedAt      time.Time
	Lines           []HardwareLine
	Calls           []HardwareCall
	Messages        []HardwareMessage
	DeliveryReports []HardwareMessageDeliveryReport
}

type HardwareSnapshotResult struct {
	// MessagesCreated covers sent messages too, CreatedIncomingMessages does not.
	MessagesCreated          bool
	CreatedIncomingMessages  []Message
	CreatedIncomingCalls     []Call
	TerminalCalls            []Call
	HandledDeliveryReportIDs []string
	LineIDsByEndpoint        map[string]string
}

type IOSPushTokenKind string

const (
	IOSPushTokenAPNS IOSPushTokenKind = "apns"
	IOSPushTokenVoIP IOSPushTokenKind = "voip"
)

type IOSPushTarget struct {
	CredentialID string
	UserID       string
	Token        string
	Environment  string
	BundleID     string
}

type HardwareCommand struct {
	RequestID     string
	Operation     string
	PayloadDigest []byte
	Status        string
	ResourceID    string
	ErrorCode     string
	CreatedAt     string
	UpdatedAt     string
}

type HardwareLine struct {
	ID                  string
	Manufacturer        string
	Model               string
	Firmware            string
	HardwareRevision    string
	DeviceIdentifier    string
	EquipmentIdentifier string
	PhysicalDevice      string
	PrimaryPort         string
	Ports               []HardwarePort
	AccessTechnologies  *uint32
	State               string
	SignalKnown         bool
	SignalQuality       uint32
	SignalDBM           *int64
	SignalRSRQ          *int64
	SignalRSRP          *int64
	SignalSNR           *float64
	PhoneNumber         string
	ReportedPhoneNumber string
	ICCID               string
	IMSI                string
	Operator            string
	HomeOperatorCode    string
	HomeOperatorName    string
	HomeCountryISO      string
	Capabilities        LineCapabilities
}

type HardwareCall struct {
	ConnectedAt     time.Time
	TerminatedAt    time.Time
	AppID           string
	RequestID       string
	LineID          string
	EndpointLineID  string `json:"endpoint_line_id"`
	LocalPhone      string
	LineIMSI        string
	LineICCID       string
	HomeCountryISO  string
	EndpointCallID  string
	Number          string
	ReportedNumber  string
	Direction       string
	Phase           string
	Bearer          string
	StateReason     string
	StateReasonCode int64
	Multiparty      bool
	AudioPort       string
	AudioEncoding   string
	AudioResolution string
	AudioRate       uint32
	MediaAvailable  bool
	Revision        int64
	ObservedAt      time.Time
}

type HardwareMessage struct {
	RequestID               string
	LineID                  string
	EndpointLineID          string `json:"endpoint_line_id"`
	EndpointMessageID       string
	IMSI                    string
	ICCID                   string
	LocalPhone              string
	HomeCountryISO          string
	Number                  string
	ReportedNumber          string
	Text                    string
	Direction               string
	State                   string
	StateCode               int64
	DeliveryStatus          MessageDeliveryStatus
	MessageReference        uint32
	MessageReferenceKnown   bool
	DeliveryReportRequested bool
	DeliveryReportTrackable bool
	Revision                int64
	Timestamp               time.Time
	ObservedAt              time.Time
}

type HardwareMessageDeliveryReport struct {
	EndpointReportID      string
	LineID                string
	EndpointLineID        string
	HomeCountryISO        string
	Number                string
	MessageReference      uint32
	MessageReferenceKnown bool
	DeliveryState         uint32
	DeliveryStateKnown    bool
	Timestamp             time.Time
	ObservedAt            time.Time
}

type CallControlTarget struct {
	AppID          string
	LineID         string
	EndpointLineID string
	EndpointCallID string
	Number         string
	Direction      string
	Phase          string
	Bearer         string
	Revision       int64
}

type LineCallPolicyValue string

const (
	LineCallPolicyFollowGlobal LineCallPolicyValue = "follow_global"
	LineCallPolicyReceive      LineCallPolicyValue = "receive"
	LineCallPolicyDND          LineCallPolicyValue = "do_not_disturb"
)

type MessageDeliveryReportSupport string

const (
	MessageDeliveryReportSupportUnknown     MessageDeliveryReportSupport = "unknown"
	MessageDeliveryReportSupportUnsupported MessageDeliveryReportSupport = "unsupported"
)

type MessageDeliveryPolicy struct {
	LineID                 string                       `json:"line_id"`
	DeliveryReportsEnabled bool                         `json:"delivery_reports_enabled"`
	DeliveryReportsSupport MessageDeliveryReportSupport `json:"delivery_reports_support"`
	Revision               int64                        `json:"revision"`
}

type EffectiveCallPolicyValue string

const (
	EffectiveCallPolicyReceive EffectiveCallPolicyValue = "receive"
	EffectiveCallPolicyDND     EffectiveCallPolicyValue = "do_not_disturb"
)

type GlobalCallSettings struct {
	ReceiveCalls bool   `json:"receive_calls"`
	Revision     int64  `json:"revision"`
	UpdatedAt    string `json:"updated_at"`
}

type LineSettings struct {
	DefaultLineID string `json:"default_line_id"`
	Revision      int64  `json:"revision"`
	UpdatedAt     string `json:"updated_at"`
}

type SystemLanguage string

const (
	SystemLanguageAuto SystemLanguage = "auto"
	SystemLanguageZhCN SystemLanguage = "zh-CN"
	SystemLanguageZhTW SystemLanguage = "zh-TW"
	SystemLanguageEnUS SystemLanguage = "en-US"
	SystemLanguageJaJP SystemLanguage = "ja-JP"
	SystemLanguageViVN SystemLanguage = "vi-VN"
	SystemLanguageEsES SystemLanguage = "es-ES"
	SystemLanguageDeDE SystemLanguage = "de-DE"
	SystemLanguageFrFR SystemLanguage = "fr-FR"
	SystemLanguagePtBR SystemLanguage = "pt-BR"
)

type SystemSettings struct {
	Language  SystemLanguage `json:"language"`
	Revision  int64          `json:"revision"`
	UpdatedAt string         `json:"updated_at"`
}

type LineCallPolicy struct {
	LineID    string              `json:"line_id"`
	Policy    LineCallPolicyValue `json:"policy"`
	Revision  int64               `json:"revision"`
	UpdatedAt string              `json:"updated_at"`
}

type EffectiveCallPolicy struct {
	LineID         string                   `json:"line_id"`
	Policy         EffectiveCallPolicyValue `json:"policy"`
	GlobalRevision int64                    `json:"global_revision"`
	LineRevision   int64                    `json:"line_revision"`
}

type CallPolicyConfiguration struct {
	Global    GlobalCallSettings
	Line      LineCallPolicy
	Effective EffectiveCallPolicy
}

const (
	IncomingCallActionPending       = "pending"
	IncomingCallActionSending       = "sending"
	IncomingCallActionSucceeded     = "succeeded"
	IncomingCallActionFailed        = "failed"
	IncomingCallActionIndeterminate = "indeterminate"
	IncomingCallActionSkipped       = "skipped"
)

type IncomingCallAction struct {
	CallID          string
	LineID          string
	EndpointLineID  string
	EndpointCallID  string
	EffectivePolicy EffectiveCallPolicyValue
	GlobalRevision  int64
	LineRevision    int64
	RequestID       string
	Status          string
	ErrorCode       string
	CreatedAt       string
	UpdatedAt       string
}
