#include "sha.h"
#include "base64.h"
#include "sha256x2.h"

#ifdef __APPLE__

// CommonCrypto uses the SHA instructions of the chip. The OpenSSL package is
// built with "no-asm": the same hashes there are plain C, several times slower.
#include <CommonCrypto/CommonDigest.h>

typedef CC_SHA1_CTX SHA1Context;
typedef CC_SHA256_CTX SHA256Context;
#define SHA1_INIT CC_SHA1_Init
#define SHA1_UPDATE CC_SHA1_Update
#define SHA1_FINAL CC_SHA1_Final
#define SHA256_INIT CC_SHA256_Init
#define SHA256_UPDATE CC_SHA256_Update
#define SHA256_FINAL CC_SHA256_Final

#else

#include <openssl/sha.h>

typedef SHA_CTX SHA1Context;
typedef SHA256_CTX SHA256Context;
#define SHA1_INIT ::SHA1_Init
#define SHA1_UPDATE ::SHA1_Update
#define SHA1_FINAL ::SHA1_Final
#define SHA256_INIT ::SHA256_Init
#define SHA256_UPDATE ::SHA256_Update
#define SHA256_FINAL ::SHA256_Final

#endif

// Lengths are 32 bits in CommonCrypto: larger inputs go through in parts.
static const size_t kMaxPart = (size_t)1 << 30;

#define SHA_STREAM(NAME, CONTEXT, SIZE, INIT, UPDATE, FINAL) \
NAME::NAME() \
{ \
	static_assert(sizeof(CONTEXT) <= sizeof(m_context), "context too small"); \
	memset(m_context, 0, sizeof(m_context)); \
	INIT((CONTEXT*)m_context); \
} \
void NAME::Update(const uint8_t* data, size_t size) \
{ \
	while (size > 0) { \
		size_t part = min(size, kMaxPart); \
		UPDATE((CONTEXT*)m_context, data, (uint32_t)part); \
		data += part; \
		size -= part; \
	} \
} \
string NAME::Final() \
{ \
	uint8_t hash[SIZE]; \
	FINAL(hash, (CONTEXT*)m_context); \
	return string((const char*)hash, SIZE); \
} \
string NAME::Save() const \
{ \
	return string((const char*)m_context, sizeof(CONTEXT)); \
} \
bool NAME::Load(const string& strState) \
{ \
	if (strState.size() != sizeof(CONTEXT)) { \
		return false; \
	} \
	memcpy(m_context, strState.data(), strState.size()); \
	return true; \
}

SHA_STREAM(ZSHA1Stream, SHA1Context, 20, SHA1_INIT, SHA1_UPDATE, SHA1_FINAL)
SHA_STREAM(ZSHA256Stream, SHA256Context, 32, SHA256_INIT, SHA256_UPDATE, SHA256_FINAL)

void ZSHA::Digest1(const uint8_t* data, size_t size, uint8_t* hash)
{
	SHA1Context ctx;
	SHA1_INIT(&ctx);
	while (size > 0) {
		size_t part = min(size, kMaxPart);
		SHA1_UPDATE(&ctx, data, (uint32_t)part);
		data += part;
		size -= part;
	}
	SHA1_FINAL(hash, &ctx);
}

void ZSHA::Digest256(const uint8_t* data, size_t size, uint8_t* hash)
{
	SHA256Context ctx;
	SHA256_INIT(&ctx);
	while (size > 0) {
		size_t part = min(size, kMaxPart);
		SHA256_UPDATE(&ctx, data, (uint32_t)part);
		data += part;
		size -= part;
	}
	SHA256_FINAL(hash, &ctx);
}

void ZSHA::Pages256(const uint8_t* data, size_t size, size_t page, uint8_t* hashes)
{
#ifdef ZSIGN_SHA256_X2
	while (size >= 2 * page) {
		SHA256x2(data, data + page, page, hashes, hashes + 32);
		data += 2 * page;
		size -= 2 * page;
		hashes += 64;
	}
#endif
	while (size > 0) {
		size_t part = min(size, page);
		Digest256(data, part, hashes);
		data += part;
		size -= part;
		hashes += 32;
	}
}

bool ZSHA::SHA1(uint8_t* data, size_t size, string& strOutput)
{
	strOutput.clear();
	uint8_t hash[20];
	ZSHA::Digest1(data, size, hash);
	strOutput.append((const char*)hash, 20);
	return true;
}

bool ZSHA::SHA256(uint8_t* data, size_t size, string& strOutput)
{
	strOutput.clear();
	uint8_t hash[32];
	ZSHA::Digest256(data, size, hash);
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
	if (NULL == pBase) {
		sSize = 0;
	}
	if (sSize >= 1024 * 1024) { // worth another core
		ZFile::WillRead(pBase, sSize);
		ZParallel::For(2, [&](size_t i) {
			if (0 == i) {
				ZSHA::SHA1(pBase, sSize, strSHA1);
			} else {
				ZSHA::SHA256(pBase, sSize, strSHA256);
			}
		});
	} else {
		ZSHA::SHA1(pBase, sSize, strSHA1);
		ZSHA::SHA256(pBase, sSize, strSHA256);
	}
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
