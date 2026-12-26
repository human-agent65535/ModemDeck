package phone

import (
	"strconv"
	"strings"

	"github.com/nyaruka/phonenumbers/v2"
)

// Country is where a number belongs. Several countries can share a calling code.
type Country struct {
	Region      string
	CallingCode string
}

// DestinationCountry is where a number goes that is typed for a line, read just as it is when it is dialed. It is
// empty for short codes, which stay with the network of the line, and for what cannot be dialed.
func DestinationCountry(value, homeRegion string) Country {
	address, err := ParseDestination(value, homeRegion)
	if err != nil || address.Kind != KindSubscriber {
		return Country{}
	}
	_, compact, _, _ := normalizeSyntax(value)
	number, err := phonenumbers.ParseAndKeepRawInput(compact, CanonicalRegion(homeRegion))
	if err != nil {
		return Country{}
	}
	// Several countries can share a calling code, and the number does not always tell them apart.
	region := CanonicalRegion(phonenumbers.GetRegionCodeForNumber(number))
	if region == "" && readWithoutCountryCode(number) {
		region = CanonicalRegion(homeRegion)
	}
	if region == "" {
		return Country{}
	}
	return Country{Region: region, CallingCode: strconv.Itoa(int(number.GetCountryCode()))}
}

// LocalNumber reads a number without a country code as one of the country where the line is now, which is another
// than its own. It is empty unless that country has such a number, and the line would dial a different one. A mobile
// number of the own country is left alone: whoever types one means it.
func LocalNumber(value, homeRegion, servingRegion string) (Country, string) {
	home, serving := CanonicalRegion(homeRegion), CanonicalRegion(servingRegion)
	_, compact, digits, err := normalizeSyntax(value)
	if err != nil || home == "" || serving == "" || home == serving || digits <= MaxShortCodeDigits ||
		strings.HasPrefix(compact, "+") || strings.HasPrefix(compact, "00") {
		return Country{}, ""
	}
	local, err := phonenumbers.ParseAndKeepRawInput(compact, serving)
	if err != nil || !readWithoutCountryCode(local) || !phonenumbers.IsValidNumber(local) {
		return Country{}, ""
	}
	number := phonenumbers.Format(local, phonenumbers.E164)
	if dialed, err := phonenumbers.ParseAndKeepRawInput(compact, home); err == nil {
		kind := phonenumbers.GetNumberType(dialed)
		if !readWithoutCountryCode(dialed) || number == phonenumbers.Format(dialed, phonenumbers.E164) ||
			kind == phonenumbers.MOBILE || kind == phonenumbers.FIXED_LINE_OR_MOBILE {
			return Country{}, ""
		}
	}
	return Country{Region: serving, CallingCode: strconv.Itoa(int(local.GetCountryCode()))}, number
}

func readWithoutCountryCode(number *phonenumbers.PhoneNumber) bool {
	return number.GetCountryCodeSource() == phonenumbers.PhoneNumber_FROM_DEFAULT_COUNTRY
}
