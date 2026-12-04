package store

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"strings"

	"github.com/human-agent65535/modemdeck/internal/auth"
	"github.com/human-agent65535/modemdeck/internal/identity"
	"github.com/human-agent65535/modemdeck/internal/phone"
)

var (
	ErrContactNotFound         = errors.New("contact not found")
	ErrContactRevisionConflict = errors.New("contact revision conflict")
	ErrContactValidation       = errors.New("contact validation failed")
	ErrContactPhoneConflict    = errors.New("contact phone conflict")
)

type ContactNotFoundError struct {
	ContactID string
}

func (e *ContactNotFoundError) Error() string {
	if e == nil || e.ContactID == "" {
		return ErrContactNotFound.Error()
	}
	return fmt.Sprintf("%s: %s", ErrContactNotFound, e.ContactID)
}

func (e *ContactNotFoundError) Unwrap() error {
	return ErrContactNotFound
}

type ContactRevisionConflictError struct {
	ContactID        string
	ExpectedRevision int64
	ActualRevision   int64
}

func (e *ContactRevisionConflictError) Error() string {
	if e == nil {
		return ErrContactRevisionConflict.Error()
	}
	return fmt.Sprintf(
		"%s: %s expected %d, actual %d",
		ErrContactRevisionConflict,
		e.ContactID,
		e.ExpectedRevision,
		e.ActualRevision,
	)
}

func (e *ContactRevisionConflictError) Unwrap() error {
	return ErrContactRevisionConflict
}

type ContactValidationError struct {
	Field string
	Code  string
}

func (e *ContactValidationError) Error() string {
	if e == nil {
		return ErrContactValidation.Error()
	}
	if e.Field == "" {
		return fmt.Sprintf("%s: %s", ErrContactValidation, e.Code)
	}
	return fmt.Sprintf("%s: %s (%s)", ErrContactValidation, e.Field, e.Code)
}

func (e *ContactValidationError) Unwrap() error {
	return ErrContactValidation
}

type ContactPhoneConflictError struct {
	PhoneID           string
	CanonicalE164     string
	ExistingContactID string
}

func (e *ContactPhoneConflictError) Error() string {
	if e == nil {
		return ErrContactPhoneConflict.Error()
	}
	phone := e.CanonicalE164
	if phone == "" {
		phone = e.PhoneID
	}
	if e.ExistingContactID == "" {
		return fmt.Sprintf("%s: %s", ErrContactPhoneConflict, phone)
	}
	return fmt.Sprintf("%s: %s belongs to %s", ErrContactPhoneConflict, phone, e.ExistingContactID)
}

func (e *ContactPhoneConflictError) Unwrap() error {
	return ErrContactPhoneConflict
}

type normalizedContactInput struct {
	displayName     string
	avatar          string
	notes           string
	preferredLineID string
	favorite        bool
	revision        int64
	phones          []normalizedContactPhone
}

type normalizedContactPhone struct {
	id             string
	label          string
	originalNumber string
	canonicalE164  string
	region         string
	primary        bool
}

type contactQueryer interface {
	QueryContext(context.Context, string, ...any) (*sql.Rows, error)
	QueryRowContext(context.Context, string, ...any) *sql.Row
}

func (s *Store) Contact(ctx context.Context, id string) (Contact, error) {
	contactID, err := validateContactID(id)
	if err != nil {
		return Contact{}, err
	}
	return contactByID(ctx, s.database, contactID)
}

func (s *Store) CreateContact(ctx context.Context, input ContactInput) (Contact, error) {
	normalized, err := normalizeContactInput(input, true)
	if err != nil {
		return Contact{}, err
	}
	for index := range normalized.phones {
		normalized.phones[index].id, err = identity.NewUUID()
		if err != nil {
			return Contact{}, fmt.Errorf("generate contact phone id: %w", err)
		}
	}
	contactID, err := identity.NewUUID()
	if err != nil {
		return Contact{}, fmt.Errorf("generate contact id: %w", err)
	}

	transaction, err := s.database.BeginTx(ctx, nil)
	if err != nil {
		return Contact{}, fmt.Errorf("begin create contact: %w", err)
	}
	defer transaction.Rollback()

	if err := findContactPhoneConflict(ctx, transaction, normalized.phones, ""); err != nil {
		return Contact{}, err
	}
	if normalized.preferredLineID != "" {
		if !principalCanAccessLine(ctx, normalized.preferredLineID) {
			return Contact{}, contactValidation("preferred_line_id", "unknown")
		}
		if err := requireLine(ctx, transaction, normalized.preferredLineID); err != nil {
			if errors.Is(err, ErrLineSettingsInvalidLine) {
				return Contact{}, contactValidation("preferred_line_id", "unknown")
			}
			return Contact{}, fmt.Errorf("validate preferred contact line: %w", err)
		}
	}
	if _, err := transaction.ExecContext(
		ctx,
		`INSERT INTO contacts (
			id, owner_user_id, display_name, avatar, notes, preferred_line_id, is_favorite,
			revision, created_at, updated_at
		 ) VALUES (?, ?, ?, ?, ?, ?, ?, 1, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)`,
		contactID,
		contactOwnerForCreate(ctx),
		normalized.displayName,
		normalized.avatar,
		normalized.notes,
		normalized.preferredLineID,
		normalized.favorite,
	); err != nil {
		_ = transaction.Rollback()
		return Contact{}, s.classifyContactWriteError(ctx, fmt.Errorf("insert contact: %w", err), normalized.phones, "")
	}
	if err := insertContactPhones(ctx, transaction, contactID, normalized.phones); err != nil {
		_ = transaction.Rollback()
		return Contact{}, s.classifyContactWriteError(ctx, err, normalized.phones, "")
	}

	contact, err := contactByID(ctx, transaction, contactID)
	if err != nil {
		return Contact{}, err
	}
	if err := transaction.Commit(); err != nil {
		return Contact{}, fmt.Errorf("commit create contact: %w", err)
	}
	return contact, nil
}

func (s *Store) UpdateContact(ctx context.Context, id string, input ContactInput) (Contact, error) {
	contactID, err := validateContactID(id)
	if err != nil {
		return Contact{}, err
	}
	normalized, err := normalizeContactInput(input, false)
	if err != nil {
		return Contact{}, err
	}

	transaction, err := s.database.BeginTx(ctx, nil)
	if err != nil {
		return Contact{}, fmt.Errorf("begin update contact: %w", err)
	}
	defer transaction.Rollback()

	current, err := contactByID(ctx, transaction, contactID)
	if err != nil {
		return Contact{}, err
	}
	if current.Revision != normalized.revision {
		return Contact{}, &ContactRevisionConflictError{
			ContactID:        contactID,
			ExpectedRevision: normalized.revision,
			ActualRevision:   current.Revision,
		}
	}
	if err := resolveUpdatedPhoneIDs(ctx, transaction, current.Phones, normalized.phones); err != nil {
		return Contact{}, err
	}
	if err := findContactPhoneConflict(ctx, transaction, normalized.phones, contactID); err != nil {
		return Contact{}, err
	}
	if normalized.preferredLineID != "" {
		if !principalCanAccessLine(ctx, normalized.preferredLineID) {
			return Contact{}, contactValidation("preferred_line_id", "unknown")
		}
		if err := requireLine(ctx, transaction, normalized.preferredLineID); err != nil {
			if errors.Is(err, ErrLineSettingsInvalidLine) {
				return Contact{}, contactValidation("preferred_line_id", "unknown")
			}
			return Contact{}, fmt.Errorf("validate preferred contact line: %w", err)
		}
	}

	result, err := transaction.ExecContext(
		ctx,
		`UPDATE contacts
		 SET display_name = ?, avatar = ?, notes = ?, preferred_line_id = ?, is_favorite = ?,
			revision = revision + 1, updated_at = CURRENT_TIMESTAMP
		 WHERE id = ? AND revision = ?`,
		normalized.displayName,
		normalized.avatar,
		normalized.notes,
		normalized.preferredLineID,
		normalized.favorite,
		contactID,
		normalized.revision,
	)
	if err != nil {
		return Contact{}, fmt.Errorf("update contact: %w", err)
	}
	affected, err := result.RowsAffected()
	if err != nil {
		return Contact{}, fmt.Errorf("read updated contact count: %w", err)
	}
	if affected != 1 {
		return Contact{}, contactWriteMiss(ctx, transaction, contactID, normalized.revision)
	}
	if _, err := transaction.ExecContext(ctx, "DELETE FROM contact_phones WHERE contact_id = ?", contactID); err != nil {
		return Contact{}, fmt.Errorf("replace contact phones: %w", err)
	}
	if err := insertContactPhones(ctx, transaction, contactID, normalized.phones); err != nil {
		_ = transaction.Rollback()
		return Contact{}, s.classifyContactWriteError(ctx, err, normalized.phones, contactID)
	}

	contact, err := contactByID(ctx, transaction, contactID)
	if err != nil {
		return Contact{}, err
	}
	if err := transaction.Commit(); err != nil {
		return Contact{}, fmt.Errorf("commit update contact: %w", err)
	}
	return contact, nil
}

func (s *Store) DeleteContact(ctx context.Context, id string, revision int64) error {
	return s.DeleteContacts(ctx, []ContactRevision{{ID: id, Revision: revision}})
}

func (s *Store) DeleteContacts(ctx context.Context, contacts []ContactRevision) error {
	if len(contacts) == 0 || len(contacts) > 100 {
		return contactValidation("contacts", "must_contain_between_1_and_100_items")
	}
	normalized := make([]ContactRevision, 0, len(contacts))
	seen := make(map[string]struct{}, len(contacts))
	for _, contact := range contacts {
		contactID, err := validateContactID(contact.ID)
		if err != nil {
			return err
		}
		if contact.Revision <= 0 {
			return contactValidation("revision", "must_be_positive")
		}
		if _, duplicate := seen[contactID]; duplicate {
			continue
		}
		seen[contactID] = struct{}{}
		contact.ID = contactID
		normalized = append(normalized, contact)
	}
	transaction, err := s.database.BeginTx(ctx, nil)
	if err != nil {
		return fmt.Errorf("begin delete contacts: %w", err)
	}
	defer transaction.Rollback()

	for _, contact := range normalized {
		current, err := contactByID(ctx, transaction, contact.ID)
		if err != nil {
			return err
		}
		actualRevision := current.Revision
		if actualRevision != contact.Revision {
			return &ContactRevisionConflictError{
				ContactID:        contact.ID,
				ExpectedRevision: contact.Revision,
				ActualRevision:   actualRevision,
			}
		}
		if _, err := transaction.ExecContext(
			ctx,
			"DELETE FROM contact_phones WHERE contact_id = ?",
			contact.ID,
		); err != nil {
			return fmt.Errorf("delete contact phones: %w", err)
		}
		result, err := transaction.ExecContext(
			ctx,
			"DELETE FROM contacts WHERE id = ? AND revision = ?",
			contact.ID,
			contact.Revision,
		)
		if err != nil {
			return fmt.Errorf("delete contact: %w", err)
		}
		affected, err := result.RowsAffected()
		if err != nil {
			return fmt.Errorf("read deleted contact count: %w", err)
		}
		if affected != 1 {
			return contactWriteMiss(ctx, transaction, contact.ID, contact.Revision)
		}
	}
	if err := transaction.Commit(); err != nil {
		return fmt.Errorf("commit delete contacts: %w", err)
	}
	return nil
}

type ContactIndexEntry struct {
	ID              string              `json:"id"`
	DisplayName     string              `json:"display_name"`
	Revision        int64               `json:"revision"`
	PreferredLineID string              `json:"preferred_line_id"`
	Phones          []ContactIndexPhone `json:"phones"`
}

type ContactIndexPhone struct {
	OriginalNumber string `json:"original_number"`
	CanonicalE164  string `json:"canonical_e164"`
}

func (s *Store) ContactIndex(ctx context.Context) ([]ContactIndexEntry, error) {
	statement := `SELECT contacts.id, contacts.display_name, contacts.revision, contacts.preferred_line_id,
			contact_phones.contact_id,
			contact_phones.original_number, contact_phones.canonical_e164
		FROM contacts LEFT JOIN contact_phones ON contact_phones.contact_id = contacts.id`
	var arguments []any
	if ownerUserID, scoped := contactOwnerScope(ctx); scoped {
		statement += " WHERE contacts.owner_user_id = ?"
		arguments = append(arguments, ownerUserID)
	}
	statement += ` ORDER BY COALESCE(contacts.display_name, '') COLLATE NOCASE ASC, contacts.id ASC,
		contact_phones.is_primary DESC, contact_phones.id ASC`
	rows, err := s.database.QueryContext(ctx, statement, arguments...)
	if err != nil {
		return nil, fmt.Errorf("query contact index: %w", err)
	}
	defer rows.Close()

	contacts := make([]ContactIndexEntry, 0)
	for rows.Next() {
		var contact ContactIndexEntry
		var name, preferredLineID, phoneContactID, original, canonical sql.NullString
		if err := rows.Scan(
			&contact.ID, &name, &contact.Revision, &preferredLineID, &phoneContactID, &original, &canonical,
		); err != nil {
			return nil, fmt.Errorf("scan contact index: %w", err)
		}
		if len(contacts) == 0 || contacts[len(contacts)-1].ID != contact.ID {
			contact.DisplayName = stringValue(name)
			contact.PreferredLineID = stringValue(preferredLineID)
			contact.Phones = []ContactIndexPhone{}
			contacts = append(contacts, contact)
		}
		if phoneContactID.Valid {
			contact := &contacts[len(contacts)-1]
			contact.Phones = append(contact.Phones, ContactIndexPhone{
				OriginalNumber: stringValue(original),
				CanonicalE164:  stringValue(canonical),
			})
		}
	}
	if err := rows.Err(); err != nil {
		return nil, rowsError("read contact index", err)
	}
	return contacts, nil
}

func (s *Store) Contacts(ctx context.Context, query ContactQuery) ([]Contact, error) {
	limit := queryLimit(query.Limit, query.Lookahead)
	statement := `SELECT id, owner_user_id, display_name, avatar, notes, preferred_line_id, is_favorite,
			revision, created_at, updated_at
		FROM contacts`
	arguments := []any{}
	conditions := make([]string, 0, 2)
	if ownerUserID, scoped := contactOwnerScope(ctx); scoped {
		conditions = append(conditions, "owner_user_id = ?")
		arguments = append(arguments, ownerUserID)
	}
	if strings.TrimSpace(query.Search) != "" {
		pattern := searchPattern(query.Search)
		conditions = append(conditions, `(
			LOWER(COALESCE(display_name, '')) LIKE ? ESCAPE '\' OR
			LOWER(COALESCE(notes, '')) LIKE ? ESCAPE '\' OR
			EXISTS (
				SELECT 1 FROM contact_phones
				WHERE contact_phones.contact_id = contacts.id
				AND (
					LOWER(COALESCE(contact_phones.label, '')) LIKE ? ESCAPE '\' OR
					LOWER(COALESCE(contact_phones.original_number, '')) LIKE ? ESCAPE '\' OR
					LOWER(COALESCE(contact_phones.canonical_e164, '')) LIKE ? ESCAPE '\'
				)
			))`)
		arguments = append(arguments, pattern, pattern, pattern, pattern, pattern)
	}
	if query.After != nil {
		conditions = append(conditions, `(
			COALESCE(display_name, '') COLLATE NOCASE > ? OR
			(
				COALESCE(display_name, '') COLLATE NOCASE = ? AND
				id > ?
			)
		)`)
		arguments = append(
			arguments,
			query.After.DisplayName,
			query.After.DisplayName,
			query.After.ID,
		)
	}
	if len(conditions) > 0 {
		statement += " WHERE " + strings.Join(conditions, " AND ")
	}
	statement += ` ORDER BY COALESCE(display_name, '') COLLATE NOCASE ASC, id ASC LIMIT ?`
	arguments = append(arguments, limit)

	rows, err := s.database.QueryContext(ctx, statement, arguments...)
	if err != nil {
		return nil, fmt.Errorf("query contacts: %w", err)
	}
	defer rows.Close()

	contacts := make([]Contact, 0)
	for rows.Next() {
		var (
			contact                                     Contact
			displayName, avatar, notes, preferredLineID sql.NullString
			favorite, revision                          sql.NullInt64
			createdAt, updatedAt                        sql.NullString
		)
		if err := rows.Scan(
			&contact.ID,
			&contact.OwnerUserID,
			&displayName,
			&avatar,
			&notes,
			&preferredLineID,
			&favorite,
			&revision,
			&createdAt,
			&updatedAt,
		); err != nil {
			return nil, fmt.Errorf("scan contact: %w", err)
		}
		contact.DisplayName = stringValue(displayName)
		contact.Avatar = stringValue(avatar)
		contact.Notes = stringValue(notes)
		contact.PreferredLineID = stringValue(preferredLineID)
		contact.Favorite = boolValue(favorite)
		contact.Revision = intValue(revision)
		contact.CreatedAt = stringValue(createdAt)
		contact.UpdatedAt = stringValue(updatedAt)
		contact.Phones = []ContactPhone{}
		contacts = append(contacts, contact)
	}
	if err := rows.Err(); err != nil {
		return nil, rowsError("read contacts", err)
	}
	if len(contacts) == 0 {
		return contacts, nil
	}
	if err := s.loadContactPhones(ctx, contacts); err != nil {
		return nil, err
	}
	return contacts, nil
}

func (s *Store) loadContactPhones(ctx context.Context, contacts []Contact) error {
	arguments := make([]any, 0, len(contacts))
	contactIndex := make(map[string]int, len(contacts))
	for index := range contacts {
		arguments = append(arguments, contacts[index].ID)
		contactIndex[contacts[index].ID] = index
	}
	statement := `SELECT id, contact_id, label, original_number, canonical_e164, region, is_primary
		FROM contact_phones
		WHERE contact_id IN (` + placeholders(len(arguments)) + `)
		ORDER BY contact_id ASC, is_primary DESC, id ASC`
	rows, err := s.database.QueryContext(ctx, statement, arguments...)
	if err != nil {
		return fmt.Errorf("query contact phones: %w", err)
	}
	defer rows.Close()

	for rows.Next() {
		var (
			phone                                         ContactPhone
			contactID, label, original, canonical, region sql.NullString
			primary                                       sql.NullInt64
		)
		if err := rows.Scan(
			&phone.ID,
			&contactID,
			&label,
			&original,
			&canonical,
			&region,
			&primary,
		); err != nil {
			return fmt.Errorf("scan contact phone: %w", err)
		}
		phone.Label = stringValue(label)
		phone.OriginalNumber = stringValue(original)
		phone.CanonicalE164 = stringValue(canonical)
		phone.Region = stringValue(region)
		phone.Primary = boolValue(primary)
		if index, exists := contactIndex[stringValue(contactID)]; exists {
			contacts[index].Phones = append(contacts[index].Phones, phone)
		}
	}
	return rowsError("read contact phones", rows.Err())
}

func validateContactID(id string) (string, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return "", contactValidation("id", "required")
	}
	return id, nil
}

func normalizeContactInput(input ContactInput, creating bool) (normalizedContactInput, error) {
	if creating && input.Revision != 0 {
		return normalizedContactInput{}, contactValidation("revision", "not_allowed")
	}
	if !creating && input.Revision <= 0 {
		return normalizedContactInput{}, contactValidation("revision", "must_be_positive")
	}

	displayName := strings.TrimSpace(input.DisplayName)
	if displayName == "" {
		return normalizedContactInput{}, contactValidation("display_name", "required")
	}
	if len([]rune(displayName)) > MaxContactDisplayNameLength {
		return normalizedContactInput{}, contactValidation("display_name", "too_long")
	}
	avatar, err := normalizeContactAvatar(input.Avatar)
	if err != nil {
		return normalizedContactInput{}, err
	}
	notes := strings.TrimSpace(input.Notes)
	if len([]rune(notes)) > MaxContactNotesLength {
		return normalizedContactInput{}, contactValidation("notes", "too_long")
	}
	if len(input.Phones) == 0 {
		return normalizedContactInput{}, contactValidation("phones", "required")
	}
	if len(input.Phones) > MaxContactPhones {
		return normalizedContactInput{}, contactValidation("phones", "too_many")
	}

	preferredLineID := strings.TrimSpace(input.PreferredLineID)
	if len(preferredLineID) > 64 {
		return normalizedContactInput{}, contactValidation("preferred_line_id", "too_long")
	}

	normalized := normalizedContactInput{
		displayName:     displayName,
		avatar:          avatar,
		notes:           notes,
		preferredLineID: preferredLineID,
		favorite:        input.Favorite,
		revision:        input.Revision,
		phones:          make([]normalizedContactPhone, 0, len(input.Phones)),
	}
	canonicalSeen := make(map[string]struct{}, len(input.Phones))
	requestedIDSeen := make(map[string]struct{}, len(input.Phones))
	primaryCount := 0
	for index, phone := range input.Phones {
		field := fmt.Sprintf("phones[%d]", index)
		id := strings.TrimSpace(phone.ID)
		if creating && id != "" {
			return normalizedContactInput{}, contactValidation(field+".id", "not_allowed")
		}
		if id != "" {
			if _, duplicate := requestedIDSeen[id]; duplicate {
				return normalizedContactInput{}, contactValidation(field+".id", "duplicate")
			}
			requestedIDSeen[id] = struct{}{}
		}
		label := strings.TrimSpace(phone.Label)
		if label == "" {
			return normalizedContactInput{}, contactValidation(field+".label", "required")
		}
		if len([]rune(label)) > MaxContactPhoneLabelLength {
			return normalizedContactInput{}, contactValidation(field+".label", "too_long")
		}
		original, canonical, region, err := normalizeContactNumber(
			phone.Number,
			phone.Region,
			field+".number",
		)
		if err != nil {
			return normalizedContactInput{}, err
		}
		if _, duplicate := canonicalSeen[canonical]; duplicate {
			return normalizedContactInput{}, contactValidation(field+".number", "duplicate")
		}
		canonicalSeen[canonical] = struct{}{}
		if phone.Primary {
			primaryCount++
		}
		normalized.phones = append(normalized.phones, normalizedContactPhone{
			id:             id,
			label:          label,
			originalNumber: original,
			canonicalE164:  canonical,
			region:         region,
			primary:        phone.Primary,
		})
	}
	if primaryCount != 1 {
		return normalizedContactInput{}, contactValidation("phones", "exactly_one_primary_required")
	}
	return normalized, nil
}

func normalizeContactAvatar(value string) (string, error) {
	value = strings.TrimSpace(value)
	if value == "" {
		return "", nil
	}
	if len(value) > MaxContactAvatarDataLength {
		return "", contactValidation("avatar", "too_large")
	}

	header, encoded, found := strings.Cut(value, ",")
	if !found || encoded == "" {
		return "", contactValidation("avatar", "invalid_data_url")
	}
	var expectedType string
	switch header {
	case "data:image/jpeg;base64":
		expectedType = "jpeg"
	case "data:image/png;base64":
		expectedType = "png"
	case "data:image/webp;base64":
		expectedType = "webp"
	default:
		return "", contactValidation("avatar", "unsupported_type")
	}
	decoded, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || len(decoded) == 0 {
		return "", contactValidation("avatar", "invalid_base64")
	}
	if len(decoded) > MaxContactAvatarBytes {
		return "", contactValidation("avatar", "too_large")
	}

	validType := false
	switch expectedType {
	case "jpeg":
		validType = len(decoded) >= 3 &&
			decoded[0] == 0xff && decoded[1] == 0xd8 && decoded[2] == 0xff
	case "png":
		validType = len(decoded) >= 8 &&
			bytes.Equal(decoded[:8], []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'})
	case "webp":
		validType = len(decoded) >= 12 &&
			bytes.Equal(decoded[:4], []byte("RIFF")) &&
			bytes.Equal(decoded[8:12], []byte("WEBP"))
	}
	if !validType {
		return "", contactValidation("avatar", "content_type_mismatch")
	}
	return value, nil
}

func normalizeContactNumber(number, region, field string) (string, string, string, error) {
	address, err := phone.ParseSubscriber(number, region)
	if err == nil {
		parseRegion := strings.ToUpper(strings.TrimSpace(region))
		if strings.HasPrefix(strings.TrimSpace(number), "+") {
			parseRegion = ""
		}
		return address.Original, address.E164, parseRegion, nil
	}
	var numberError *phone.Error
	if errors.As(err, &numberError) {
		return "", "", "", contactValidation(field, string(numberError.Code))
	}
	return "", "", "", contactValidation(field, "invalid")
}

func resolveUpdatedPhoneIDs(
	ctx context.Context,
	queryer contactQueryer,
	current []ContactPhone,
	phones []normalizedContactPhone,
) error {
	currentByID := make(map[string]ContactPhone, len(current))
	currentByCanonical := make(map[string]ContactPhone, len(current))
	for _, phone := range current {
		currentByID[phone.ID] = phone
		currentByCanonical[phone.CanonicalE164] = phone
	}

	resolvedIDs := make(map[string]struct{}, len(phones))
	for index := range phones {
		phone := &phones[index]
		switch {
		case phone.id != "":
			if _, owned := currentByID[phone.id]; !owned {
				owner, exists, err := contactPhoneOwner(ctx, queryer, phone.id)
				if err != nil {
					return err
				}
				if exists {
					return &ContactPhoneConflictError{
						PhoneID:           phone.id,
						CanonicalE164:     phone.canonicalE164,
						ExistingContactID: owner,
					}
				}
				return contactValidation(fmt.Sprintf("phones[%d].id", index), "unknown")
			}
		case currentByCanonical[phone.canonicalE164].ID != "":
			phone.id = currentByCanonical[phone.canonicalE164].ID
		default:
			id, err := identity.NewUUID()
			if err != nil {
				return fmt.Errorf("generate contact phone id: %w", err)
			}
			phone.id = id
		}
		if _, duplicate := resolvedIDs[phone.id]; duplicate {
			return contactValidation(fmt.Sprintf("phones[%d].id", index), "duplicate")
		}
		resolvedIDs[phone.id] = struct{}{}
	}
	return nil
}

func contactPhoneOwner(ctx context.Context, queryer contactQueryer, phoneID string) (string, bool, error) {
	var owner sql.NullString
	err := queryer.QueryRowContext(
		ctx,
		"SELECT contact_id FROM contact_phones WHERE id = ?",
		phoneID,
	).Scan(&owner)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err != nil {
		return "", false, fmt.Errorf("query contact phone owner: %w", err)
	}
	return stringValue(owner), true, nil
}

func findContactPhoneConflict(
	ctx context.Context,
	queryer contactQueryer,
	phones []normalizedContactPhone,
	excludeContactID string,
) error {
	if len(phones) == 0 {
		return nil
	}

	idArguments := make([]any, 0, len(phones)+1)
	for _, phone := range phones {
		idArguments = append(idArguments, phone.id)
	}
	statement := `SELECT id, contact_id
		FROM contact_phones
		WHERE id IN (` + placeholders(len(phones)) + `)`
	if excludeContactID != "" {
		statement += " AND contact_id <> ?"
		idArguments = append(idArguments, excludeContactID)
	}
	rows, err := queryer.QueryContext(ctx, statement, idArguments...)
	if err != nil {
		return fmt.Errorf("query contact phone id conflicts: %w", err)
	}
	idOwners := make(map[string]string)
	for rows.Next() {
		var phoneID, owner sql.NullString
		if err := rows.Scan(&phoneID, &owner); err != nil {
			rows.Close()
			return fmt.Errorf("scan contact phone id conflict: %w", err)
		}
		idOwners[stringValue(phoneID)] = stringValue(owner)
	}
	if err := rows.Close(); err != nil {
		return fmt.Errorf("close contact phone id conflicts: %w", err)
	}
	if err := rows.Err(); err != nil {
		return fmt.Errorf("read contact phone id conflicts: %w", err)
	}
	for _, phone := range phones {
		if owner, conflict := idOwners[phone.id]; conflict {
			return &ContactPhoneConflictError{
				PhoneID:           phone.id,
				CanonicalE164:     phone.canonicalE164,
				ExistingContactID: owner,
			}
		}
	}
	return nil
}

func insertContactPhones(
	ctx context.Context,
	transaction *sql.Tx,
	contactID string,
	phones []normalizedContactPhone,
) error {
	for _, phone := range phones {
		if _, err := transaction.ExecContext(
			ctx,
			`INSERT INTO contact_phones
				(id, contact_id, label, original_number, canonical_e164, region, is_primary)
			 VALUES (?, ?, ?, ?, ?, ?, ?)`,
			phone.id,
			contactID,
			phone.label,
			phone.originalNumber,
			phone.canonicalE164,
			phone.region,
			phone.primary,
		); err != nil {
			return fmt.Errorf("insert contact phone: %w", err)
		}
	}
	return nil
}

func contactByID(ctx context.Context, queryer contactQueryer, contactID string) (Contact, error) {
	var (
		contact                                     Contact
		displayName, avatar, notes, preferredLineID sql.NullString
		favorite, revision                          sql.NullInt64
		createdAt, updatedAt                        sql.NullString
	)
	statement := `SELECT id, owner_user_id, display_name, avatar, notes, preferred_line_id, is_favorite,
			revision, created_at, updated_at
		 FROM contacts
		 WHERE id = ?`
	arguments := []any{contactID}
	if ownerUserID, scoped := contactOwnerScope(ctx); scoped {
		statement += " AND owner_user_id = ?"
		arguments = append(arguments, ownerUserID)
	}
	err := queryer.QueryRowContext(ctx, statement, arguments...).Scan(
		&contact.ID,
		&contact.OwnerUserID,
		&displayName,
		&avatar,
		&notes,
		&preferredLineID,
		&favorite,
		&revision,
		&createdAt,
		&updatedAt,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return Contact{}, &ContactNotFoundError{ContactID: contactID}
	}
	if err != nil {
		return Contact{}, fmt.Errorf("query contact: %w", err)
	}
	contact.DisplayName = stringValue(displayName)
	contact.Avatar = stringValue(avatar)
	contact.Notes = stringValue(notes)
	contact.PreferredLineID = stringValue(preferredLineID)
	contact.Favorite = boolValue(favorite)
	contact.Revision = intValue(revision)
	contact.CreatedAt = stringValue(createdAt)
	contact.UpdatedAt = stringValue(updatedAt)
	contact.Phones = []ContactPhone{}

	rows, err := queryer.QueryContext(
		ctx,
		`SELECT id, label, original_number, canonical_e164, region, is_primary
		 FROM contact_phones
		 WHERE contact_id = ?
		 ORDER BY is_primary DESC, id ASC`,
		contactID,
	)
	if err != nil {
		return Contact{}, fmt.Errorf("query contact phones: %w", err)
	}
	defer rows.Close()
	for rows.Next() {
		var (
			phone                              ContactPhone
			label, original, canonical, region sql.NullString
			primary                            sql.NullInt64
		)
		if err := rows.Scan(
			&phone.ID,
			&label,
			&original,
			&canonical,
			&region,
			&primary,
		); err != nil {
			return Contact{}, fmt.Errorf("scan contact phone: %w", err)
		}
		phone.Label = stringValue(label)
		phone.OriginalNumber = stringValue(original)
		phone.CanonicalE164 = stringValue(canonical)
		phone.Region = stringValue(region)
		phone.Primary = boolValue(primary)
		contact.Phones = append(contact.Phones, phone)
	}
	if err := rows.Err(); err != nil {
		return Contact{}, fmt.Errorf("read contact phones: %w", err)
	}
	return contact, nil
}

func contactOwnerScope(ctx context.Context) (string, bool) {
	principal, ok := auth.PrincipalFromContext(ctx)
	if !ok {
		return "", false
	}
	return principal.UserID, true
}

func contactOwnerForCreate(ctx context.Context) string {
	if ownerUserID, scoped := contactOwnerScope(ctx); scoped {
		return ownerUserID
	}
	return auth.InitialAdminUserID
}

func (s *Store) ContactNameForNumber(ctx context.Context, number string) (string, error) {
	principal, scoped := auth.PrincipalFromContext(ctx)
	number = strings.TrimSpace(number)
	if !scoped || number == "" {
		return "", nil
	}
	var name string
	err := s.database.QueryRowContext(ctx, `
		SELECT COALESCE(MAX(contact.display_name), '')
		FROM contact_phones AS phone
		JOIN contacts AS contact ON contact.id = phone.contact_id
		WHERE phone.canonical_e164 = ?
			AND contact.owner_user_id = ?
		GROUP BY phone.canonical_e164
		HAVING COUNT(DISTINCT contact.id) = 1
	`, number, principal.UserID).Scan(&name)
	if errors.Is(err, sql.ErrNoRows) {
		return "", nil
	}
	if err != nil {
		return "", fmt.Errorf("resolve contact name: %w", err)
	}
	return strings.TrimSpace(name), nil
}

func contactRevision(ctx context.Context, queryer contactQueryer, contactID string) (int64, error) {
	var revision sql.NullInt64
	err := queryer.QueryRowContext(
		ctx,
		"SELECT revision FROM contacts WHERE id = ?",
		contactID,
	).Scan(&revision)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, &ContactNotFoundError{ContactID: contactID}
	}
	if err != nil {
		return 0, fmt.Errorf("query contact revision: %w", err)
	}
	return intValue(revision), nil
}

func contactWriteMiss(
	ctx context.Context,
	queryer contactQueryer,
	contactID string,
	expectedRevision int64,
) error {
	actualRevision, err := contactRevision(ctx, queryer, contactID)
	if err != nil {
		return err
	}
	return &ContactRevisionConflictError{
		ContactID:        contactID,
		ExpectedRevision: expectedRevision,
		ActualRevision:   actualRevision,
	}
}

func (s *Store) classifyContactWriteError(
	ctx context.Context,
	err error,
	phones []normalizedContactPhone,
	excludeContactID string,
) error {
	if err == nil ||
		errors.Is(err, ErrContactNotFound) ||
		errors.Is(err, ErrContactRevisionConflict) ||
		errors.Is(err, ErrContactValidation) ||
		errors.Is(err, ErrContactPhoneConflict) {
		return err
	}
	if conflict := findContactPhoneConflict(ctx, s.database, phones, excludeContactID); conflict != nil {
		if errors.Is(conflict, ErrContactPhoneConflict) {
			return conflict
		}
	}
	return err
}

func contactValidation(field, code string) error {
	return &ContactValidationError{Field: field, Code: code}
}
