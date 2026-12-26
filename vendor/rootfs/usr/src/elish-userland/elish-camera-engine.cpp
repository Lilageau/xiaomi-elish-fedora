// SPDX-License-Identifier: GPL-2.0-only
// Native libcamera viewfinder + full-resolution still-capture engine for
// Xiaomi Mi Pad 5 Pro (xiaomi-elish): OV13B10 13MP rear + OV8856 8MP front.

#include <algorithm>
#include <atomic>
#include <cmath>
#include <csignal>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <fstream>
#include <iostream>
#include <linux/dma-buf.h>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <thread>
#include <unistd.h>
#include <vector>

#include <jpeglib.h>

#include <libcamera/camera.h>
#include <libcamera/camera_manager.h>
#include <libcamera/control_ids.h>
#include <libcamera/formats.h>
#include <libcamera/framebuffer_allocator.h>
#include <libcamera/property_ids.h>
#include <libcamera/request.h>
#include <libcamera/stream.h>

using namespace libcamera;

namespace {

constexpr const char *kFlashDir = "/sys/class/leds/white:flash";
constexpr uint32_t kPreviewW = 1920;
constexpr uint32_t kPreviewH = 1080;
constexpr uint32_t kRearStillW = 4200;
constexpr uint32_t kRearStillH = 3120;
constexpr uint32_t kFrontStillW = 3272;
constexpr uint32_t kFrontStillH = 2464;
constexpr int kJpegQuality = 94;

std::atomic<bool> g_stop{false};

void writeSysfs(const char *attr, const std::string &value)
{
	std::string path = std::string(kFlashDir) + "/" + attr;
	std::ofstream ofs(path);
	if (ofs.is_open())
		ofs << value << "\n";
}

void flashOff()
{
	writeSysfs("brightness", "0");
}

void handleSignal(int)
{
	g_stop.store(true);
	int fd = ::open("/sys/class/leds/white:flash/brightness", O_WRONLY | O_CLOEXEC);
	if (fd >= 0) {
		(void)::write(fd, "0\n", 2);
		::close(fd);
	}
}

std::string jsonEscape(const std::string &s)
{
	std::string out;
	out.reserve(s.size() + 4);
	for (char c : s) {
		if (c == '"' || c == '\\') {
			out.push_back('\\');
			out.push_back(c);
		} else if (c == '\n') {
			out += "\\n";
		} else {
			out.push_back(c);
		}
	}
	return out;
}

void emitJson(const std::string &line)
{
	std::cout << line << "\n" << std::flush;
}

void emitError(const std::string &msg)
{
	emitJson("{\"event\":\"error\",\"message\":\"" + jsonEscape(msg) + "\"}");
}

void rotate180InPlace(uint8_t *buf, uint32_t w, uint32_t h)
{
	auto *px = reinterpret_cast<uint32_t *>(buf);
	std::reverse(px, px + static_cast<size_t>(w) * h);
}

// Compute center-ROI green-channel Laplacian variance at stride 4.
double computeSharpness(const uint8_t *xrgb, uint32_t w, uint32_t h, uint32_t stride)
{
	const uint32_t x0 = w / 4;
	const uint32_t x1 = (w * 3) / 4;
	const uint32_t y0 = h / 4;
	const uint32_t y1 = (h * 3) / 4;
	constexpr uint32_t step = 4;

	double sum = 0.0;
	uint64_t count = 0;
	for (uint32_t y = y0 + step; y + step < y1; y += step) {
		const uint8_t *rowC = xrgb + static_cast<size_t>(y) * stride;
		const uint8_t *rowU = xrgb + static_cast<size_t>(y - step) * stride;
		const uint8_t *rowD = xrgb + static_cast<size_t>(y + step) * stride;
		for (uint32_t x = x0 + step; x + step < x1; x += step) {
			const int c = rowC[x * 4 + 1];
			const int l = rowC[(x - step) * 4 + 1];
			const int r = rowC[(x + step) * 4 + 1];
			const int u = rowU[x * 4 + 1];
			const int d = rowD[x * 4 + 1];
			const int lap = 4 * c - l - r - u - d;
			sum += static_cast<double>(lap * lap);
			count++;
		}
	}
	return count ? (sum / static_cast<double>(count)) : 0.0;
}

// Little-endian EXIF APP1 builder (zero external libexif dependency).
struct ExifBuilder {
	std::vector<uint8_t> buf;

	void put16(uint16_t v)
	{
		buf.push_back(v & 0xff);
		buf.push_back((v >> 8) & 0xff);
	}
	void put32(uint32_t v)
	{
		buf.push_back(v & 0xff);
		buf.push_back((v >> 8) & 0xff);
		buf.push_back((v >> 16) & 0xff);
		buf.push_back((v >> 24) & 0xff);
	}
	void patch32(size_t pos, uint32_t v)
	{
		buf[pos + 0] = v & 0xff;
		buf[pos + 1] = (v >> 8) & 0xff;
		buf[pos + 2] = (v >> 16) & 0xff;
		buf[pos + 3] = (v >> 24) & 0xff;
	}
	void putEntry(uint16_t tag, uint16_t type, uint32_t count, uint32_t valueOrOff)
	{
		put16(tag);
		put16(type);
		put32(count);
		put32(valueOrOff);
	}
};

uint16_t orientationToExif(int deg)
{
	switch ((deg % 360 + 360) % 360) {
	case 90:
		return 6;
	case 180:
		return 3;
	case 270:
		return 8;
	default:
		return 1;
	}
}

std::vector<uint8_t> buildExifApp1(bool isRear, int orientationDeg, int32_t exposureUs, float gain)
{
	ExifBuilder ex;
	// "Exif\0\0"
	ex.buf = { 'E', 'x', 'i', 'f', 0, 0 };
	const size_t tiffBase = ex.buf.size();

	// TIFF header: little-endian, magic 42, IFD0 offset 8
	ex.buf.push_back('I');
	ex.buf.push_back('I');
	ex.put16(0x002a);
	ex.put32(8);

	std::time_t now = std::time(nullptr);
	std::tm tmBuf{};
	localtime_r(&now, &tmBuf);
	char dt[20];
	std::snprintf(dt, sizeof(dt), "%04d:%02d:%02d %02d:%02d:%02d",
		      tmBuf.tm_year + 1900, tmBuf.tm_mon + 1, tmBuf.tm_mday,
		      tmBuf.tm_hour, tmBuf.tm_min, tmBuf.tm_sec);

	const std::string makeStr = "Xiaomi";
	const std::string modelStr = isRear ? "Mi Pad 5 Pro (OV13B10)" : "Mi Pad 5 Pro (OV8856)";
	const std::string swStr = "elish-camera";
	const std::string dtStr = dt;

	// IFD0: 6 entries (tags must be ascending)
	ex.put16(6);
	size_t makeOffPos = ex.buf.size() + 8;
	ex.putEntry(0x010f, 2, static_cast<uint32_t>(makeStr.size() + 1), 0);
	size_t modelOffPos = ex.buf.size() + 8;
	ex.putEntry(0x0110, 2, static_cast<uint32_t>(modelStr.size() + 1), 0);
	ex.putEntry(0x0112, 3, 1, orientationToExif(orientationDeg));
	size_t swOffPos = ex.buf.size() + 8;
	ex.putEntry(0x0131, 2, static_cast<uint32_t>(swStr.size() + 1), 0);
	size_t dtOffPos = ex.buf.size() + 8;
	ex.putEntry(0x0132, 2, static_cast<uint32_t>(dtStr.size() + 1), 0);
	size_t exifPtrPos = ex.buf.size() + 8;
	ex.putEntry(0x8769, 4, 1, 0);
	ex.put32(0); // next IFD offset

	auto appendStr = [&](size_t patchPos, const std::string &s) {
		ex.patch32(patchPos, static_cast<uint32_t>(ex.buf.size() - tiffBase));
		ex.buf.insert(ex.buf.end(), s.begin(), s.end());
		ex.buf.push_back(0);
	};
	appendStr(makeOffPos, makeStr);
	appendStr(modelOffPos, modelStr);
	appendStr(swOffPos, swStr);
	appendStr(dtOffPos, dtStr);

	// SubIFD (Exif): 7 entries (ascending)
	ex.patch32(exifPtrPos, static_cast<uint32_t>(ex.buf.size() - tiffBase));
	ex.put16(7);
	size_t expOffPos = ex.buf.size() + 8;
	ex.putEntry(0x829a, 5, 1, 0); // ExposureTime RATIONAL
	const uint16_t iso = static_cast<uint16_t>(std::clamp(std::lround(100.0f * std::max(gain, 1.0f)), 50L, 6400L));
	ex.putEntry(0x8827, 3, 1, iso); // ISOSpeedRatings SHORT
	size_t dtOrigOffPos = ex.buf.size() + 8;
	ex.putEntry(0x9003, 2, static_cast<uint32_t>(dtStr.size() + 1), 0);
	size_t flOffPos = ex.buf.size() + 8;
	ex.putEntry(0x920a, 5, 1, 0); // FocalLength RATIONAL
	ex.putEntry(0xa001, 3, 1, 1); // ColorSpace = sRGB
	ex.putEntry(0xa403, 3, 1, 0); // WhiteBalance = Auto
	ex.putEntry(0xa405, 3, 1, 26); // FocalLengthIn35mmFilm
	ex.put32(0);

	// Data area for SubIFD
	ex.patch32(expOffPos, static_cast<uint32_t>(ex.buf.size() - tiffBase));
	ex.put32(static_cast<uint32_t>(std::max(exposureUs, 1)));
	ex.put32(1000000);
	appendStr(dtOrigOffPos, dtStr);
	ex.patch32(flOffPos, static_cast<uint32_t>(ex.buf.size() - tiffBase));
	ex.put32(isRear ? 367 : 260);
	ex.put32(100);

	return ex.buf;
}

bool saveJpegXrgb(const std::string &path,
		  const uint8_t *xrgb,
		  uint32_t w,
		  uint32_t h,
		  uint32_t stride,
		  bool isRear,
		  int orientationDeg,
		  int32_t exposureUs,
		  float gain)
{
	FILE *fp = std::fopen(path.c_str(), "wb");
	if (!fp)
		return false;

	jpeg_compress_struct cinfo{};
	jpeg_error_mgr jerr{};
	cinfo.err = jpeg_std_error(&jerr);
	jpeg_create_compress(&cinfo);
	jpeg_stdio_dest(&cinfo, fp);

	cinfo.image_width = w;
	cinfo.image_height = h;
	cinfo.input_components = 3;
	cinfo.in_color_space = JCS_RGB;
	jpeg_set_defaults(&cinfo);
	jpeg_set_quality(&cinfo, kJpegQuality, TRUE);
	jpeg_start_compress(&cinfo, TRUE);

	auto exif = buildExifApp1(isRear, orientationDeg, exposureUs, gain);
	jpeg_write_marker(&cinfo, JPEG_APP0 + 1, exif.data(), static_cast<unsigned int>(exif.size()));

	std::vector<uint8_t> rowRgb(static_cast<size_t>(w) * 3);
	while (cinfo.next_scanline < cinfo.image_height) {
		const uint8_t *src = xrgb + static_cast<size_t>(cinfo.next_scanline) * stride;
		for (uint32_t x = 0; x < w; x++) {
			// libcamera XRGB8888 on little-endian is B, G, R, X
			rowRgb[x * 3 + 0] = src[x * 4 + 2];
			rowRgb[x * 3 + 1] = src[x * 4 + 1];
			rowRgb[x * 3 + 2] = src[x * 4 + 0];
		}
		JSAMPROW rowPtr = rowRgb.data();
		jpeg_write_scanlines(&cinfo, &rowPtr, 1);
	}

	jpeg_finish_compress(&cinfo);
	jpeg_destroy_compress(&cinfo);
	std::fclose(fp);
	return true;
}

class DmaBufMap {
public:
	DmaBufMap(int fd, size_t offset, size_t length)
		: fd_(fd), len_(length)
	{
		dma_buf_sync s{ DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ };
		(void)ioctl(fd_, DMA_BUF_IOCTL_SYNC, &s);
		ptr_ = mmap(nullptr, len_, PROT_READ, MAP_SHARED, fd_, static_cast<off_t>(offset));
		if (ptr_ == MAP_FAILED)
			ptr_ = nullptr;
	}
	~DmaBufMap()
	{
		if (ptr_)
			munmap(ptr_, len_);
		dma_buf_sync s{ DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ };
		(void)ioctl(fd_, DMA_BUF_IOCTL_SYNC, &s);
	}
	const uint8_t *data() const { return static_cast<const uint8_t *>(ptr_); }

private:
	int fd_;
	size_t len_;
	void *ptr_ = nullptr;
};

struct FrameMeta {
	int afState = 0;
	float lensPos = 0.0f;
	int fom = 0;
	int32_t expUs = 0;
	float gain = 1.0f;
	int32_t cct = 5000;
};

FrameMeta readMeta(const Request *req)
{
	FrameMeta m;
	const ControlList &md = req->metadata();
	if (auto v = md.get(controls::AfState))
		m.afState = *v;
	if (auto v = md.get(controls::LensPosition))
		m.lensPos = *v;
	if (auto v = md.get(controls::FocusFoM))
		m.fom = *v;
	if (auto v = md.get(controls::ExposureTime))
		m.expUs = *v;
	if (auto v = md.get(controls::AnalogueGain))
		m.gain = *v;
	if (auto v = md.get(controls::ColourTemperature))
		m.cct = *v;
	return m;
}

class CameraEngine {
public:
	CameraEngine() = default;
	~CameraEngine()
	{
		stopStream();
		closeCamera();
		closeShm();
		flashOff();
		if (cm_)
			cm_->stop();
	}

	bool init()
	{
		cm_ = std::make_unique<CameraManager>();
		if (cm_->start() != 0) {
			emitError("Failed to start libcamera CameraManager");
			return false;
		}
		for (auto &cam : cm_->cameras()) {
			std::string id = cam->id();
			if (id.find("ac4f000") != std::string::npos || id.find("ov13b10") != std::string::npos)
				rearId_ = id;
			else if (id.find("ac50000") != std::string::npos || id.find("ov8856") != std::string::npos)
				frontId_ = id;
			else {
				auto loc = cam->properties().get(properties::Location);
				if (loc && *loc == properties::CameraLocationBack && rearId_.empty())
					rearId_ = id;
				else if (loc && *loc == properties::CameraLocationFront && frontId_.empty())
					frontId_ = id;
			}
		}
		if (rearId_.empty() && frontId_.empty()) {
			emitError("No cameras detected by libcamera");
			return false;
		}
		return true;
	}

	bool openShm(uint32_t maxW, uint32_t maxH)
	{
		closeShm();
		shmFrameSize_ = static_cast<size_t>(maxW) * maxH * 4;
		shmTotalSize_ = shmFrameSize_ * 2;
		shmPath_ = "/dev/shm/elish-camera-preview-" + std::to_string(::getpid());
		shmFd_ = ::open(shmPath_.c_str(), O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
		if (shmFd_ < 0)
			return false;
		if (::ftruncate(shmFd_, static_cast<off_t>(shmTotalSize_)) != 0) {
			closeShm();
			return false;
		}
		shmPtr_ = static_cast<uint8_t *>(
			mmap(nullptr, shmTotalSize_, PROT_READ | PROT_WRITE, MAP_SHARED, shmFd_, 0));
		if (shmPtr_ == MAP_FAILED) {
			shmPtr_ = nullptr;
			closeShm();
			return false;
		}
		return true;
	}

	void closeShm()
	{
		if (shmPtr_) {
			munmap(shmPtr_, shmTotalSize_);
			shmPtr_ = nullptr;
		}
		if (shmFd_ >= 0) {
			::close(shmFd_);
			shmFd_ = -1;
		}
		if (!shmPath_.empty()) {
			::unlink(shmPath_.c_str());
			shmPath_.clear();
		}
	}

	bool openCamera(bool rear)
	{
		stopStream();
		closeCamera();
		const std::string &id = rear ? rearId_ : frontId_;
		if (id.empty()) {
			emitError(rear ? "Rear camera not available" : "Front camera not available");
			return false;
		}
		camera_ = cm_->get(id);
		if (!camera_ || camera_->acquire() != 0) {
			camera_.reset();
			emitError("Failed to acquire camera " + id);
			return false;
		}
		isRear_ = rear;
		sensorRotation_ = camera_->properties().get(properties::Rotation).value_or(0);
		return true;
	}

	void closeCamera()
	{
		if (camera_) {
			camera_->release();
			camera_.reset();
		}
	}

	bool startPreview()
	{
		stopStream();
		if (!camera_)
			return false;
		auto cfg = camera_->generateConfiguration({ StreamRole::Viewfinder });
		if (!cfg || cfg->empty()) {
			emitError("Failed to generate viewfinder configuration");
			return false;
		}
		StreamConfiguration &sc = cfg->at(0);
		sc.pixelFormat = formats::XRGB8888;
		sc.size = { kPreviewW, kPreviewH };
		sc.bufferCount = 4;
		if (cfg->validate() == CameraConfiguration::Invalid) {
			emitError("Invalid viewfinder configuration");
			return false;
		}
		if (camera_->configure(cfg.get()) != 0) {
			emitError("Failed to configure viewfinder");
			return false;
		}
		curW_ = sc.size.width;
		curH_ = sc.size.height;
		curStride_ = sc.stride;
		if (!shmPtr_ || shmFrameSize_ < static_cast<size_t>(curW_) * curH_ * 4) {
			if (!openShm(curW_, curH_)) {
				emitError("Failed to allocate preview shm buffer");
				return false;
			}
		}

		stream_ = sc.stream();
		allocator_ = std::make_unique<FrameBufferAllocator>(camera_);
		if (allocator_->allocate(stream_) < 0) {
			emitError("Failed to allocate viewfinder buffers");
			return false;
		}

		requests_.clear();
		for (const auto &buf : allocator_->buffers(stream_)) {
			auto req = camera_->createRequest();
			if (!req || req->addBuffer(stream_, buf.get()) != 0) {
				emitError("Failed to create viewfinder request");
				return false;
			}
			requests_.push_back(std::move(req));
		}

		streaming_ = true;
		camera_->requestCompleted.connect(this, &CameraEngine::onPreviewRequestComplete);
		ControlList startCtrls;
		if (isRear_) {
			startCtrls.set(controls::AfMode, afMode_);
			if (afMode_ == controls::AfModeManual)
				startCtrls.set(controls::LensPosition, manualLensDiopters_);
		}
		if (camera_->start(&startCtrls) != 0) {
			streaming_ = false;
			camera_->requestCompleted.disconnect(this, &CameraEngine::onPreviewRequestComplete);
			emitError("Failed to start viewfinder");
			return false;
		}
		for (auto &req : requests_)
			camera_->queueRequest(req.get());

		emitJson("{\"event\":\"started\",\"camera\":\"" + std::string(isRear_ ? "rear" : "front") +
			 "\",\"width\":" + std::to_string(curW_) +
			 ",\"height\":" + std::to_string(curH_) + "}");
		return true;
	}

	void stopStream()
	{
		if (!camera_)
			return;
		if (streaming_) {
			streaming_ = false;
			camera_->stop();
			camera_->requestCompleted.disconnect(this, &CameraEngine::onPreviewRequestComplete);
		}
		requests_.clear();
		allocator_.reset();
		stream_ = nullptr;
	}

	void setAfMode(const std::string &mode)
	{
		std::lock_guard<std::mutex> lock(ctrlMutex_);
		if (mode == "continuous") {
			afMode_ = controls::AfModeContinuous;
			pendingAfModeSet_ = true;
		} else if (mode == "auto") {
			afMode_ = controls::AfModeAuto;
			pendingAfModeSet_ = true;
		} else if (mode == "manual") {
			afMode_ = controls::AfModeManual;
			pendingAfModeSet_ = true;
		}
	}

	void triggerAf()
	{
		std::lock_guard<std::mutex> lock(ctrlMutex_);
		afMode_ = controls::AfModeAuto;
		pendingAfModeSet_ = true;
		pendingAfTrigger_ = true;
	}

	void setManualLens(float diopters)
	{
		std::lock_guard<std::mutex> lock(ctrlMutex_);
		afMode_ = controls::AfModeManual;
		manualLensDiopters_ = std::clamp(diopters, 0.0f, 10.0f);
		pendingAfModeSet_ = true;
		pendingLensSet_ = true;
	}

	void setFlashMode(const std::string &mode)
	{
		flashMode_ = mode;
		if (!isRear_) {
			flashOff();
			return;
		}
		if (mode == "torch") {
			writeSysfs("brightness", "40");
		} else {
			flashOff();
		}
	}

	bool captureStill(const std::string &outPath, int orientationDeg)
	{
		const bool wasStreaming = streaming_;
		const bool rear = isRear_;
		const float lockedLens = lastMeta_.lensPos;
		const int32_t prevExpUs = lastMeta_.expUs;
		const float prevGain = lastMeta_.gain;
		const bool needFlash = rear && (flashMode_ == "on" ||
						(flashMode_ == "auto" && (static_cast<double>(prevExpUs) * prevGain > 60000.0)));

		stopStream();
		if (!camera_) {
			emitError("No camera open for capture");
			return false;
		}

		if (needFlash) {
			writeSysfs("flash_brightness", "1200000");
			writeSysfs("flash_timeout", "800000");
			writeSysfs("brightness", "100");
			usleep(120000);
		}

		auto cfg = camera_->generateConfiguration({ StreamRole::StillCapture });
		if (!cfg || cfg->empty()) {
			if (needFlash && flashMode_ != "torch")
				flashOff();
			emitError("Failed to generate still configuration");
			if (wasStreaming)
				startPreview();
			return false;
		}
		StreamConfiguration &sc = cfg->at(0);
		sc.pixelFormat = formats::XRGB8888;
		sc.size = rear ? Size{ kRearStillW, kRearStillH } : Size{ kFrontStillW, kFrontStillH };
		sc.bufferCount = 4;
		if (cfg->validate() == CameraConfiguration::Invalid) {
			if (needFlash && flashMode_ != "torch")
				flashOff();
			emitError("Invalid still configuration");
			if (wasStreaming)
				startPreview();
			return false;
		}
		if (camera_->configure(cfg.get()) != 0) {
			if (needFlash && flashMode_ != "torch")
				flashOff();
			emitError("Failed to configure still capture");
			if (wasStreaming)
				startPreview();
			return false;
		}

		Stream *stillStream = sc.stream();
		auto alloc = std::make_unique<FrameBufferAllocator>(camera_);
		if (alloc->allocate(stillStream) < 0) {
			if (needFlash && flashMode_ != "torch")
				flashOff();
			emitError("Failed to allocate still buffers");
			if (wasStreaming)
				startPreview();
			return false;
		}

		std::vector<std::unique_ptr<Request>> reqs;
		for (const auto &buf : alloc->buffers(stillStream)) {
			auto req = camera_->createRequest();
			if (!req || req->addBuffer(stillStream, buf.get()) != 0) {
				if (needFlash && flashMode_ != "torch")
					flashOff();
				emitError("Failed to create still request");
				if (wasStreaming)
					startPreview();
				return false;
			}
			reqs.push_back(std::move(req));
		}

		stillStream_ = stillStream;
		stillReceived_.store(0);
		stillWaitAf_ = (!wasStreaming && rear);
		stillAfLockedFrame_ = -1;
		stillTotal_ = wasStreaming ? 5 : (rear ? 64 : 8); // extra warmup/AF if oneshot
		stillSkip_ = wasStreaming ? 2 : 5;
		stillBestScore_ = -1.0;
		stillBestBuf_.clear();
		stillBestMeta_ = FrameMeta{};
		stillW_ = sc.size.width;
		stillH_ = sc.size.height;
		stillStride_ = sc.stride;
		stillTightStride_ = static_cast<size_t>(stillW_) * 4;
		stillWasStreaming_ = wasStreaming;
		stillRear_ = rear;
		stillLockedLens_ = lockedLens;

		camera_->requestCompleted.connect(this, &CameraEngine::onStillRequestComplete);
		ControlList sCtrls;
		if (rear && wasStreaming) {
			sCtrls.set(controls::AfMode, controls::AfModeManual);
			sCtrls.set(controls::LensPosition, lockedLens);
		}
		if (camera_->start(&sCtrls) != 0) {
			camera_->requestCompleted.disconnect(this, &CameraEngine::onStillRequestComplete);
			stillStream_ = nullptr;
			if (needFlash && flashMode_ != "torch")
				flashOff();
			emitError("Failed to start still capture");
			if (wasStreaming)
				startPreview();
			return false;
		}
		for (auto &req : reqs) {
			if (rear && wasStreaming) {
				req->controls().set(controls::AfMode, controls::AfModeManual);
				req->controls().set(controls::LensPosition, lockedLens);
			}
			camera_->queueRequest(req.get());
		}

		// Wait up to 12 seconds for AF lock + 3-frame Lucky-Frame burst.
		for (int t = 0; t < 1200 && stillReceived_.load() < stillTotal_ && !g_stop.load(); t++)
			usleep(10000);

		camera_->stop();
		camera_->requestCompleted.disconnect(this, &CameraEngine::onStillRequestComplete);
		stillStream_ = nullptr;
		if (needFlash && flashMode_ != "torch")
			flashOff();

		bool ok = false;
		size_t fileSize = 0;
		if (!stillBestBuf_.empty()) {
			ok = saveJpegXrgb(outPath, stillBestBuf_.data(), stillW_, stillH_,
					  static_cast<uint32_t>(stillTightStride_),
					  rear, orientationDeg, stillBestMeta_.expUs, stillBestMeta_.gain);
			if (ok) {
				std::ifstream ifs(outPath, std::ios::binary | std::ios::ate);
				if (ifs.is_open())
					fileSize = static_cast<size_t>(ifs.tellg());
			}
		}

		if (ok) {
			std::ostringstream oss;
			oss << "{\"event\":\"captured\",\"path\":\"" << jsonEscape(outPath)
			    << "\",\"width\":" << stillW_
			    << ",\"height\":" << stillH_
			    << ",\"size\":" << fileSize
			    << ",\"sharpness\":" << static_cast<int>(std::lround(stillBestScore_))
			    << ",\"exp_us\":" << stillBestMeta_.expUs
			    << ",\"gain\":" << stillBestMeta_.gain
			    << ",\"flash\":" << (needFlash ? "true" : "false")
			    << "}";
			emitJson(oss.str());
		} else {
			emitError("Failed to save still JPEG to " + outPath);
		}

		if (wasStreaming && !g_stop.load())
			startPreview();
		return ok;
	}

private:
	void onStillRequestComplete(Request *req)
	{
		bool done = false;
		if (req->status() != Request::RequestCancelled && stillStream_) {
			int idx = ++stillReceived_;
			FrameMeta m = readMeta(req);
			if (stillWaitAf_ && stillAfLockedFrame_ < 0 && m.afState == controls::AfStateFocused) {
				stillAfLockedFrame_ = idx;
				stillSkip_ = idx;
				stillTotal_ = idx + 3;
			}
			const bool scoreThis = stillWaitAf_
				? (stillAfLockedFrame_ >= 0 && idx > stillSkip_) || (idx >= stillTotal_ - 2)
				: (idx > stillSkip_);
			if (scoreThis) {
				FrameBuffer *fb = req->buffers().at(stillStream_);
				const auto &pl = fb->planes()[0];
				DmaBufMap map(pl.fd.get(), pl.offset, pl.length);
				if (map.data()) {
					double score = computeSharpness(map.data(), stillW_, stillH_, stillStride_);
					std::lock_guard<std::mutex> lk(stillMtx_);
					if (score > stillBestScore_ || stillBestBuf_.empty()) {
						stillBestScore_ = score;
						stillBestMeta_ = m;
						stillBestBuf_.resize(stillTightStride_ * stillH_);
						for (uint32_t y = 0; y < stillH_; y++) {
							std::memcpy(stillBestBuf_.data() + y * stillTightStride_,
								    map.data() + static_cast<size_t>(y) * stillStride_,
								    stillTightStride_);
						}
						if (sensorRotation_ == 180)
							rotate180InPlace(stillBestBuf_.data(), stillW_, stillH_);
					}
				}
			}
			done = (idx >= stillTotal_);
		}
		if (!done && stillReceived_.load() < stillTotal_ && !g_stop.load()) {
			req->reuse(Request::ReuseBuffers);
			if (stillRear_ && stillWasStreaming_) {
				req->controls().set(controls::AfMode, controls::AfModeManual);
				req->controls().set(controls::LensPosition, stillLockedLens_);
			}
			camera_->queueRequest(req);
		}
	}

	void onPreviewRequestComplete(Request *req)
	{
		if (!streaming_ || req->status() == Request::RequestCancelled)
			return;

		FrameBuffer *fb = req->buffers().at(stream_);
		const auto &pl = fb->planes()[0];
		FrameMeta m = readMeta(req);
		lastMeta_ = m;

		const int slot = nextSlot_;
		nextSlot_ ^= 1;
		const size_t offset = static_cast<size_t>(slot) * shmFrameSize_;
		const size_t tightStride = static_cast<size_t>(curW_) * 4;
		if (shmPtr_) {
			DmaBufMap map(pl.fd.get(), pl.offset, pl.length);
			if (map.data()) {
				uint8_t *dst = shmPtr_ + offset;
				if (curStride_ == tightStride) {
					std::memcpy(dst, map.data(), tightStride * curH_);
				} else {
					for (uint32_t y = 0; y < curH_; y++) {
						std::memcpy(dst + y * tightStride,
							    map.data() + static_cast<size_t>(y) * curStride_,
							    tightStride);
					}
				}
				if (sensorRotation_ == 180)
					rotate180InPlace(dst, curW_, curH_);
			}
		}

		std::ostringstream oss;
		oss << "{\"event\":\"frame\",\"shm\":\"" << shmPath_
		    << "\",\"slot\":" << slot
		    << ",\"offset\":" << offset
		    << ",\"width\":" << curW_
		    << ",\"height\":" << curH_
		    << ",\"stride\":" << tightStride
		    << ",\"af_state\":" << m.afState
		    << ",\"lens_pos\":" << m.lensPos
		    << ",\"fom\":" << m.fom
		    << ",\"exp_us\":" << m.expUs
		    << ",\"gain\":" << m.gain
		    << ",\"cct\":" << m.cct
		    << "}";
		emitJson(oss.str());

		req->reuse(Request::ReuseBuffers);
		{
			std::lock_guard<std::mutex> lock(ctrlMutex_);
			if (isRear_) {
				if (pendingAfModeSet_) {
					req->controls().set(controls::AfMode, afMode_);
					pendingAfModeSet_ = false;
				}
				if (pendingAfTrigger_) {
					req->controls().set(controls::AfTrigger, controls::AfTriggerStart);
					pendingAfTrigger_ = false;
				}
				if (pendingLensSet_) {
					req->controls().set(controls::LensPosition, manualLensDiopters_);
					pendingLensSet_ = false;
				}
			}
		}
		if (streaming_)
			camera_->queueRequest(req);
	}

	std::unique_ptr<CameraManager> cm_;
	std::string rearId_;
	std::string frontId_;
	std::shared_ptr<Camera> camera_;
	std::unique_ptr<FrameBufferAllocator> allocator_;
	std::vector<std::unique_ptr<Request>> requests_;
	Stream *stream_ = nullptr;
	std::atomic<bool> streaming_{false};
	bool isRear_ = true;
	int32_t sensorRotation_ = 0;

	uint32_t curW_ = kPreviewW;
	uint32_t curH_ = kPreviewH;
	uint32_t curStride_ = kPreviewW * 4;
	std::string shmPath_;
	int shmFd_ = -1;
	uint8_t *shmPtr_ = nullptr;
	size_t shmFrameSize_ = 0;
	size_t shmTotalSize_ = 0;
	int nextSlot_ = 0;

	std::mutex ctrlMutex_;
	int afMode_ = controls::AfModeContinuous;
	float manualLensDiopters_ = 1.6f;
	bool pendingAfModeSet_ = false;
	bool pendingAfTrigger_ = false;
	bool pendingLensSet_ = false;
	std::string flashMode_ = "off";
	FrameMeta lastMeta_;

	std::mutex stillMtx_;
	Stream *stillStream_ = nullptr;
	std::atomic<int> stillReceived_{0};
	int stillTotal_ = 5;
	int stillSkip_ = 2;
	bool stillWaitAf_ = false;
	int stillAfLockedFrame_ = -1;
	double stillBestScore_ = -1.0;
	std::vector<uint8_t> stillBestBuf_;
	FrameMeta stillBestMeta_;
	uint32_t stillW_ = 0;
	uint32_t stillH_ = 0;
	uint32_t stillStride_ = 0;
	size_t stillTightStride_ = 0;
	bool stillWasStreaming_ = false;
	bool stillRear_ = true;
	float stillLockedLens_ = 0.0f;
};

} // namespace

int main(int argc, char **argv)
{
	std::signal(SIGTERM, handleSignal);
	std::signal(SIGINT, handleSignal);
	std::signal(SIGHUP, handleSignal);
	std::atexit(flashOff);

	bool oneshot = false;
	bool startRear = true;
	int orientation = 0;
	std::string outPath;
	std::string flashMode = "off";

	for (int i = 1; i < argc; i++) {
		std::string a = argv[i];
		if (a == "--oneshot") {
			oneshot = true;
		} else if (a == "--camera" && i + 1 < argc) {
			std::string c = argv[++i];
			startRear = (c != "front");
		} else if (a == "--out" && i + 1 < argc) {
			outPath = argv[++i];
		} else if (a == "--orientation" && i + 1 < argc) {
			orientation = std::atoi(argv[++i]);
		} else if (a == "--flash" && i + 1 < argc) {
			flashMode = argv[++i];
		} else if (a == "--help" || a == "-h") {
			std::cout << "Usage: elish-camera-engine [--oneshot --camera rear|front --out path.jpg --orientation 0|90|180|270 --flash off|auto|on|torch]\n";
			return 0;
		}
	}

	CameraEngine engine;
	if (!engine.init())
		return 1;
	if (!engine.openCamera(startRear))
		return 1;
	engine.setFlashMode(flashMode);

	if (oneshot) {
		if (outPath.empty()) {
			emitError("--out is required with --oneshot");
			return 2;
		}
		return engine.captureStill(outPath, orientation) ? 0 : 1;
	}

	if (!engine.startPreview())
		return 1;

	std::string line;
	while (!g_stop.load() && std::getline(std::cin, line)) {
		std::istringstream iss(line);
		std::string cmd;
		if (!(iss >> cmd))
			continue;
		if (cmd == "quit" || cmd == "exit") {
			break;
		} else if (cmd == "switch") {
			std::string which;
			iss >> which;
			bool rear = (which != "front");
			engine.setFlashMode("off");
			if (engine.openCamera(rear))
				engine.startPreview();
		} else if (cmd == "af_mode") {
			std::string m;
			iss >> m;
			engine.setAfMode(m);
		} else if (cmd == "af_trigger") {
			engine.triggerAf();
		} else if (cmd == "lens") {
			float d = 1.6f;
			iss >> d;
			engine.setManualLens(d);
		} else if (cmd == "flash") {
			std::string f;
			iss >> f;
			engine.setFlashMode(f);
		} else if (cmd == "capture") {
			std::string path;
			int deg = 0;
			iss >> path >> deg;
			if (!path.empty())
				engine.captureStill(path, deg);
		}
	}

	return 0;
}
