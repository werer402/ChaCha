package main

import (
	"encoding/binary"
	"errors"
	"sync"

	"github.com/gen2brain/malgo"
)

const sampleRate = 16000
const recordingLimit = sampleRate * 2 * 20

type audioCapture struct {
	context *malgo.AllocatedContext
	device  *malgo.Device
	mu      sync.Mutex
	samples []byte
}

func startCapture() (*audioCapture, error) {
	ctx, err := malgo.InitContext(nil, malgo.ContextConfig{}, nil)
	if err != nil {
		return nil, errors.New("не удалось открыть аудиосистему")
	}
	record := &audioCapture{context: ctx}
	config := malgo.DefaultDeviceConfig(malgo.Capture)
	config.SampleRate = sampleRate
	config.Capture.Format = malgo.FormatS16
	config.Capture.Channels = 1
	device, err := malgo.InitDevice(ctx.Context, config, malgo.DeviceCallbacks{Data: func(_, input []byte, _ uint32) {
		record.mu.Lock()
		defer record.mu.Unlock()
		count := min(len(input), recordingLimit-len(record.samples))
		record.samples = append(record.samples, input[:count]...)
	}})
	record.device = device
	if err != nil {
		record.stop()
		return nil, errors.New("микрофон недоступен. Проверьте устройство и разрешения системы")
	}
	if err = device.Start(); err != nil {
		record.stop()
		return nil, errors.New("не удалось начать запись с микрофона")
	}
	return record, nil
}

func (r *audioCapture) stop() []byte {
	if r.device != nil {
		r.device.Uninit()
		r.device = nil
	}
	_ = r.context.Uninit()
	r.context.Free()
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.samples) == 0 {
		return nil
	}
	return wav(r.samples)
}

func wav(samples []byte) []byte {
	result := make([]byte, 44+len(samples))
	copy(result[0:4], "RIFF")
	binary.LittleEndian.PutUint32(result[4:8], uint32(len(result)-8))
	copy(result[8:16], "WAVEfmt ")
	binary.LittleEndian.PutUint32(result[16:20], 16)
	binary.LittleEndian.PutUint16(result[20:22], 1)
	binary.LittleEndian.PutUint16(result[22:24], 1)
	binary.LittleEndian.PutUint32(result[24:28], sampleRate)
	binary.LittleEndian.PutUint32(result[28:32], sampleRate*2)
	binary.LittleEndian.PutUint16(result[32:34], 2)
	binary.LittleEndian.PutUint16(result[34:36], 16)
	copy(result[36:40], "data")
	binary.LittleEndian.PutUint32(result[40:44], uint32(len(samples)))
	copy(result[44:], samples)
	return result
}
