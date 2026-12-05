package recording

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"math"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"testing/iotest"
	"time"

	"github.com/human-agent65535/modemdeck/internal/callmedia"
)

func TestMixMonoS16LESaturatesBothDirections(t *testing.T) {
	downlink := make([]byte, 8)
	uplink := make([]byte, 8)
	values := [][2]int16{
		{20_000, 20_000},
		{-20_000, -20_000},
		{12_000, -2_000},
		{-2_000, 12_000},
	}
	for index, pair := range values {
		binary.LittleEndian.PutUint16(downlink[index*2:], uint16(pair[0]))
		binary.LittleEndian.PutUint16(uplink[index*2:], uint16(pair[1]))
	}
	mixed := mixMonoS16LE(downlink, uplink)
	want := []int16{math.MaxInt16, math.MinInt16, 10_000, 10_000}
	for index, expected := range want {
		got := int16(binary.LittleEndian.Uint16(mixed[index*2:]))
		if got != expected {
			t.Fatalf("mixed sample %d = %d, want %d", index, got, expected)
		}
	}
}

func TestOggOpusDurationPropagatesReadFailures(t *testing.T) {
	pages := createPagesForSerial(
		generateChecksumTable(), []byte{0x08, 0x00}, pageHeaderTypeEndOfStream, 960, 1, 0,
	)
	page := pages[0].data
	for name, offset := range map[string]int{
		"partial header": 1,
		"lacing":         oggPageHeaderSize,
		"partial audio":  len(page) - 1,
		"after EOS":      len(page),
	} {
		t.Run(name, func(t *testing.T) {
			stream := io.MultiReader(bytes.NewReader(page[:offset]), iotest.ErrReader(syscall.EIO))
			if _, err := oggOpusDuration(stream); !errors.Is(err, syscall.EIO) {
				t.Fatalf("read error at byte %d = %v, want EIO", offset, err)
			}
		})
	}
}

func TestWriterFinalizesCompletePagesAfterFailedPageWrite(t *testing.T) {
	files, err := newFileStore(filepath.Join(t.TempDir(), "recordings"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = files.close() })
	format := callmedia.PCMFormat{
		Encoding:      callmedia.PCMEncodingS16LE,
		SampleRate:    8000,
		Channels:      1,
		FrameDuration: 20 * time.Millisecond,
	}
	writer, relative, err := (productionWriterFactory{}).New(
		files,
		"call-torn",
		"segment-torn",
		format,
		&packetCodecFactory{},
	)
	if err != nil {
		t.Fatal(err)
	}
	frame := func(sequence uint64) callmedia.DuplexFrame {
		return callmedia.DuplexFrame{
			Sequence:    sequence,
			DownlinkPCM: make([]byte, format.FrameBytes()),
			UplinkPCM:   make([]byte, format.FrameBytes()),
		}
	}
	for sequence := uint64(1); sequence <= 2; sequence++ {
		if err := writer.Write(frame(sequence)); err != nil {
			t.Fatal(err)
		}
	}
	ogg := writer.(*oggSegmentWriter)
	ogg.ogg.stream = tornWriter{file: ogg.segment.file}
	if err := writer.Write(frame(3)); !errors.Is(err, ErrStorage) {
		t.Fatalf("torn page write error = %v, want ErrStorage", err)
	}
	duration, size, err := writer.Finalize()
	if err != nil || duration != 40*time.Millisecond {
		t.Fatalf("finalize = %v, %d, %v", duration, size, err)
	}
	file, err := os.Open(filepath.Join(files.root, relative))
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || info.Size() != size {
		t.Fatalf("published size = %v, %v, want %d", info, err, size)
	}
	parsed, err := oggOpusDuration(file)
	if err != nil || parsed != duration {
		t.Fatalf("published duration = %v, %v, want %v", parsed, err, duration)
	}
}

// tornWriter writes part of a page and then fails, as a full disk would.
type tornWriter struct {
	file *os.File
}

func (w tornWriter) Write(payload []byte) (int, error) {
	written, err := w.file.Write(payload[:len(payload)/2])
	if err != nil {
		return written, err
	}
	return written, io.ErrShortWrite
}
