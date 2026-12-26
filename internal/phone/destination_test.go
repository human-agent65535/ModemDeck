package phone

import "testing"

func TestDestinationCountryIsWhereTheNumberIsDialed(t *testing.T) {
	t.Parallel()
	for _, test := range []struct{ value, home, country string }{
		// A card from China takes every number without a country code to be Chinese, wherever it is.
		{"138 0013 8000", "CN", "CN +86"},
		{"09012345678", "CN", "CN +86"},
		{"+81 90 1234 5678", "CN", "JP +81"},
		{"+81 090 1234 5678", "CN", "JP +81"},
		{"0081 90 1234 5678", "CN", "JP +81"},
		// Countries that share a calling code are told apart by the number.
		{"604 555 0123", "US", "CA +1"},
		{"+7 701 123 4567", "CN", "KZ +7"},
		// The number does not exist, but it is dialed all the same.
		{"0312345678", "US", "US +1"},
		{"+1 031 234 5678", "CN", ""},
		{"+1 031 234 5678", "US", ""},
		// Not dialed as a number of any country, or not at all.
		{"10086", "CN", ""},
		{"*100#", "CN", ""},
		{"8613800138000", "CN", ""},
		{"13800138000", "", ""},
		{"", "CN", ""},
	} {
		if got := written(DestinationCountry(test.value, test.home)); got != test.country {
			t.Errorf("%q on a line from %s goes to %q, want %q", test.value, test.home, got, test.country)
		}
	}
}

func TestLocalNumberIsOneOfTheCountryWhereTheLineIs(t *testing.T) {
	t.Parallel()
	for _, test := range []struct{ value, home, serving, country, number string }{
		{"090-1234-5678", "CN", "JP", "JP +81", "+819012345678"},
		{"03 1234 5678", "CN", "jp", "JP +81", "+81312345678"},
		// The own country does not even have numbers of this length.
		{"09012345678", "US", "JP", "JP +81", "+819012345678"},
		// Friends at home are called from abroad as well.
		{"13800138000", "CN", "JP", "", ""},
		// Mobile numbers of the own country are left alone, whatever else has the same digits.
		{"9123 4567", "HK", "SG", "", ""},
		{"131 0234 5678", "CN", "US", "", ""},
		{"0332 345 678", "VN", "JP", "", ""},
		// It is meant for the country where the line is, though the number belongs to an island beside it.
		{"07911 123456", "CN", "GB", "GB +44", "+447911123456"},
		// Both countries read it as the same number.
		{"604 555 0123", "US", "CA", "", ""},
		// It says itself where it goes.
		{"+8613800138000", "CN", "JP", "", ""},
		{"008613800138000", "CN", "JP", "", ""},
		{"0118613800138000", "US", "JP", "", ""},
		// At home, unknown, and what no country tells apart.
		{"09012345678", "JP", "JP", "", ""},
		{"09012345678", "CN", "", "", ""},
		{"09012345678", "", "JP", "", ""},
		{"110", "CN", "JP", "", ""},
		{"", "CN", "JP", "", ""},
	} {
		country, number := LocalNumber(test.value, test.home, test.serving)
		if got := written(country); got != test.country || number != test.number {
			t.Errorf("%q on a line from %s in %s = %q %q, want %q %q",
				test.value, test.home, test.serving, got, number, test.country, test.number)
		}
		// What is offered instead must then be dialed as it says.
		if number != "" {
			if got := DestinationCountry(number, test.home).CallingCode; got != country.CallingCode {
				t.Errorf("%q then goes to +%s, want %q", number, got, test.country)
			}
		}
	}
}

func written(country Country) string {
	if country == (Country{}) {
		return ""
	}
	return country.Region + " +" + country.CallingCode
}
