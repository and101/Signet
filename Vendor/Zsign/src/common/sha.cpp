#include "sha.h"
#include "base64.h"
#include <openssl/sha.h>

// PATCH(signet): hash with CommonCrypto on Apple platforms. The OpenSSL build the app links has no assembly, so its
// SHA-1 and SHA-256 run in plain C, several times slower than CommonCrypto's hardware SHA. The digests are the same.
#ifdef __APPLE__
#include <CommonCrypto/CommonDigest.h>
// CC_SHA1 is deprecated as a security hash, but code signatures still list SHA-1 digests of resources.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

// CommonCrypto takes 32-bit lengths, so larger inputs are fed in pieces.
static const size_t kCCMaxUpdate = (size_t)1 << 30;

void ZSHA::SHA1Raw(const uint8_t* data, size_t size, uint8_t* hash)
{
	CC_SHA1_CTX ctx;
	CC_SHA1_Init(&ctx);
	while (size > 0) {
		CC_LONG len = (CC_LONG)(size < kCCMaxUpdate ? size : kCCMaxUpdate);
		CC_SHA1_Update(&ctx, data, len);
		data += len;
		size -= len;
	}
	CC_SHA1_Final(hash, &ctx);
}

void ZSHA::SHA256Raw(const uint8_t* data, size_t size, uint8_t* hash)
{
	CC_SHA256_CTX ctx;
	CC_SHA256_Init(&ctx);
	while (size > 0) {
		CC_LONG len = (CC_LONG)(size < kCCMaxUpdate ? size : kCCMaxUpdate);
		CC_SHA256_Update(&ctx, data, len);
		data += len;
		size -= len;
	}
	CC_SHA256_Final(hash, &ctx);
}

// Both digests in one pass, a chunk at a time, so each chunk is read from memory once while it's still in cache.
static void SHA1And256(const uint8_t* data, size_t size, uint8_t* hash1, uint8_t* hash256)
{
	static const size_t kChunk = (size_t)1 << 20;
	CC_SHA1_CTX ctx1;
	CC_SHA256_CTX ctx256;
	CC_SHA1_Init(&ctx1);
	CC_SHA256_Init(&ctx256);
	while (size > 0) {
		CC_LONG len = (CC_LONG)(size < kChunk ? size : kChunk);
		CC_SHA1_Update(&ctx1, data, len);
		CC_SHA256_Update(&ctx256, data, len);
		data += len;
		size -= len;
	}
	CC_SHA1_Final(hash1, &ctx1);
	CC_SHA256_Final(hash256, &ctx256);
}

// Streaming SHA-1 + SHA-256, for files read in pieces.
struct ZSHAPairCtx {
	CC_SHA1_CTX ctx1;
	CC_SHA256_CTX ctx256;
	void Init() { CC_SHA1_Init(&ctx1); CC_SHA256_Init(&ctx256); }
	void Update(const uint8_t* data, size_t size) {
		CC_SHA1_Update(&ctx1, data, (CC_LONG)size); // callers pass at most a buffer's worth
		CC_SHA256_Update(&ctx256, data, (CC_LONG)size);
	}
	void Final(uint8_t* hash1, uint8_t* hash256) { CC_SHA1_Final(hash1, &ctx1); CC_SHA256_Final(hash256, &ctx256); }
};

#pragma clang diagnostic pop
#else
struct ZSHAPairCtx {
	SHA_CTX ctx1;
	SHA256_CTX ctx256;
	void Init() { SHA1_Init(&ctx1); SHA256_Init(&ctx256); }
	void Update(const uint8_t* data, size_t size) { SHA1_Update(&ctx1, data, size); SHA256_Update(&ctx256, data, size); }
	void Final(uint8_t* hash1, uint8_t* hash256) { SHA1_Final(hash1, &ctx1); SHA256_Final(hash256, &ctx256); }
};

void ZSHA::SHA1Raw(const uint8_t* data, size_t size, uint8_t* hash)
{
	::SHA1(data, size, hash);
}

void ZSHA::SHA256Raw(const uint8_t* data, size_t size, uint8_t* hash)
{
	::SHA256(data, size, hash);
}

static void SHA1And256(const uint8_t* data, size_t size, uint8_t* hash1, uint8_t* hash256)
{
	::SHA1(data, size, hash1);
	::SHA256(data, size, hash256);
}
#endif

bool ZSHA::SHA1(uint8_t* data, size_t size, string& strOutput)
{
	strOutput.clear();
	uint8_t hash[20];
	ZSHA::SHA1Raw(data, size, hash);
	strOutput.append((const char*)hash, 20);
	return true;
}

bool ZSHA::SHA256(uint8_t* data, size_t size, string& strOutput)
{
	strOutput.clear();
	uint8_t hash[32];
	ZSHA::SHA256Raw(data, size, hash);
	strOutput.append((const char*)hash, 32);
	return true;
}

bool ZSHA::SHA1(const string& strData, string& strOutput)
{
	return ZSHA::SHA1((uint8_t*)strData.data(), strData.size(), strOutput);
}

bool ZSHA::SHA256(const string& strData, string& strOutput)
{
	return ZSHA::SHA256((uint8_t*)strData.data(), strData.size(), strOutput);
}

bool ZSHA::SHA(const string& strData, string& strSHA1, string& strSHA256)
{
	ZSHA::SHA1(strData, strSHA1);
	ZSHA::SHA256(strData, strSHA256);
	return (!strSHA1.empty() && !strSHA256.empty());
}

bool ZSHA::SHA1Text(const string& strData, string& strOutput)
{
	string strSHASum;
	ZSHA::SHA1(strData, strSHASum);

	static const char hex_lower[] = "0123456789abcdef";
	strOutput.clear();
	strOutput.reserve(strSHASum.size() * 2);
	for (size_t i = 0; i < strSHASum.size(); i++) {
		uint8_t c = (uint8_t)strSHASum[i];
		strOutput += hex_lower[c >> 4];
		strOutput += hex_lower[c & 0x0F];
	}
	return (!strOutput.empty());
}

bool ZSHA::SHAFile(const char* szFile, string& strSHA1, string& strSHA256)
{
	strSHA1.clear();
	strSHA256.clear();
	size_t sSize = 0;
	uint8_t* pBase = (uint8_t*)ZFile::MapFile(szFile, 0, 0, &sSize, true);
	// pBase may be NULL, but it's ok, because the file may be empty
	uint8_t hash1[20];
	uint8_t hash256[32];
	SHA1And256(pBase, sSize, hash1, hash256); // PATCH(signet): one pass for both digests
	strSHA1.append((const char*)hash1, 20);
	strSHA256.append((const char*)hash256, 32);
	if (NULL != pBase && sSize > 0) {
		ZFile::UnmapFile(pBase, sSize);
	}
	return (!strSHA1.empty() && !strSHA256.empty());
}

bool ZSHA::SHABase64(const string& strData, string& strSHA1Base64, string& strSHA256Base64)
{
	jbase64 b64;
	string strSHA1;
	string strSHA256;
	SHA(strData, strSHA1, strSHA256);
	strSHA1Base64 = b64.encode(strSHA1);
	strSHA256Base64 = b64.encode(strSHA256);
	return (!strSHA1Base64.empty() && !strSHA256Base64.empty());
}

bool ZSHA::SHABase64File(const char* szFile, string& strSHA1Base64, string& strSHA256Base64)
{
	jbase64 b64;
	string strSHA1;
	string strSHA256;
	SHAFile(szFile, strSHA1, strSHA256);
	strSHA1Base64 = b64.encode(strSHA1);
	strSHA256Base64 = b64.encode(strSHA256);
	return (!strSHA1Base64.empty() && !strSHA256Base64.empty());
}

void ZSHA::Print(const char* prefix, const uint8_t* hash, uint32_t size, const char* suffix)
{
	ZLog::PrintV("%s", prefix);
	for (uint32_t i = 0; i < size; i++) {
		ZLog::PrintV("%02x", hash[i]);
	}
	ZLog::PrintV("%s", suffix);
}

void ZSHA::Print(const char* prefix, const string& strSHASum, const char* suffix)
{
	Print(prefix, (const uint8_t*)strSHASum.data(), (uint32_t)strSHASum.size(), suffix);
}

void ZSHA::PrintData1(const char* prefix, const string& strData, const char* suffix)
{
	string strSHASum;
	ZSHA::SHA1(strData, strSHASum);
	Print(prefix, strSHASum, suffix);
}

void ZSHA::PrintData1(const char* prefix, uint8_t* data, size_t size, const char* suffix)
{
	string strSHASum;
	ZSHA::SHA1(data, size, strSHASum);
	Print(prefix, strSHASum, suffix);
}

void ZSHA::PrintData256(const char* prefix, const string& strData, const char* suffix)
{
	string strSHASum;
	ZSHA::SHA256(strData, strSHASum);
	Print(prefix, strSHASum, suffix);
}

void ZSHA::PrintData256(const char* prefix, uint8_t* data, size_t size, const char* suffix)
{
	string strSHASum;
	ZSHA::SHA256(data, size, strSHASum);
	Print(prefix, strSHASum, suffix);
}

// PATCH(signet): both digests of a file, read in 1 MiB pieces rather than mapped. Safe to call from several threads.
// A file that can't be read fails instead of passing as empty (mapping failures used to). Links that lead nowhere or to
// a folder hash as empty, as before. pMagic gets the first four bytes (0 if shorter), to tell Mach-O files apart.
// fnCancelled is asked between pieces; once it returns true, this gives up and returns false.
bool ZSHA::SHABase64FileStream(const char* szFile, string& strSHA1Base64, string& strSHA256Base64, uint32_t* pMagic,
							   const std::function<bool()>& fnCancelled)
{
	static const size_t kBufferSize = (size_t)1 << 20;
	thread_local vector<uint8_t> buffer;
	strSHA1Base64.clear();
	strSHA256Base64.clear();
	if (NULL != pMagic) {
		*pMagic = 0;
	}

	ZSHAPairCtx ctx;
	ctx.Init();
	int fd = open(szFile, O_RDONLY);
	if (fd < 0) {
		int nError = errno;
		struct stat st = { 0 };
		bool bExists = (0 == stat(szFile, &st)); // what a link leads to
		if (bExists && S_ISREG(st.st_mode) && EACCES == nError && 0 == chmod(szFile, 0755)) {
			fd = open(szFile, O_RDONLY); // as MapFile did for unreadable files
			nError = errno;
		}
		struct stat lst = { 0 };
		bool bEmptyLink = (0 == lstat(szFile, &lst) && S_ISLNK(lst.st_mode) && (!bExists || S_ISDIR(st.st_mode)));
		if (fd < 0 && !bEmptyLink) {
			ZLog::ErrorV(">>> Can't read file! %s, %s\n", szFile, strerror(nError));
			return false;
		}
	}
	if (fd >= 0) {
		struct stat st = { 0 };
		bool bFolder = (0 == fstat(fd, &st) && S_ISDIR(st.st_mode));
		if (!bFolder) {
			if (buffer.size() < kBufferSize) {
				buffer.resize(kBufferSize);
			}
			size_t sTotal = 0;
			while (true) {
				if (fnCancelled && fnCancelled()) {
					close(fd);
					return false;
				}
				ssize_t nRead = read(fd, buffer.data(), kBufferSize);
				if (nRead < 0 && EINTR == errno) {
					continue;
				}
				if (nRead < 0) {
					ZLog::ErrorV(">>> Can't read file! %s, %s\n", szFile, strerror(errno));
					close(fd);
					return false;
				}
				if (0 == nRead) {
					break;
				}
				if (NULL != pMagic && 0 == sTotal && nRead >= 4) {
					memcpy(pMagic, buffer.data(), 4);
				}
				sTotal += (size_t)nRead;
				ctx.Update(buffer.data(), (size_t)nRead);
			}
		}
		close(fd);
	}

	uint8_t hash1[20];
	uint8_t hash256[32];
	ctx.Final(hash1, hash256);
	jbase64 b64;
	strSHA1Base64 = b64.encode(string((const char*)hash1, 20));
	strSHA256Base64 = b64.encode(string((const char*)hash256, 32));
	return true;
}
