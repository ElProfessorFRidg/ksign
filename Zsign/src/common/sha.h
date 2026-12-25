#pragma once

#include "common.h"

// A hash made in several steps, that can be stopped, saved and taken up later.
class ZSHA1Stream
{
public:
	ZSHA1Stream();
	void Update(const uint8_t* data, size_t size);
	string Final();
	string Save() const;
	bool Load(const string& strState);

private:
	uint64_t m_context[32]; // the structure of the library in use, see sha.cpp
};

class ZSHA256Stream
{
public:
	ZSHA256Stream();
	void Update(const uint8_t* data, size_t size);
	string Final();
	string Save() const;
	bool Load(const string& strState);

private:
	uint64_t m_context[32];
};

class ZSHA
{
public:

	// Raw digests, 20 and 32 bytes, written to `hash`.
	static void Digest1(const uint8_t* data, size_t size, uint8_t* hash);
	static void Digest256(const uint8_t* data, size_t size, uint8_t* hash);
	// One SHA-256 (32 bytes) per page of `page` bytes, the last can be shorter.
	static void Pages256(const uint8_t* data, size_t size, size_t page, uint8_t* hashes);

	static bool SHA1(uint8_t* data, size_t size, string& strOutput);
	static bool SHA1(const string& strData, string& strOutput);
	static bool SHA256(uint8_t* data, size_t size, string& strOutput);
	static bool SHA256(const string& strData, string& strOutput);
	static bool SHA(const string& strData, string& strSHA1, string& strSHA256);
	static bool SHA1Text(const string& strData, string& strOutput);
	static bool SHAFile(const char* szFile, string& strSHA1, string& strSHA256);
	static bool SHABase64(const string& strData, string& strSHA1Base64, string& strSHA256Base64);
	static bool SHABase64File(const char* szFile, string& strSHA1Base64, string& strSHA256Base64);
	static void Print(const char* prefix, const uint8_t* hash, uint32_t size, const char* suffix = "\n");
	static void Print(const char* prefix, const string& strSHASum, const char* suffix = "\n");
	static void PrintData1(const char* prefix, const string& strData, const char* suffix = "\n");
	static void PrintData1(const char* prefix, uint8_t* data, size_t size, const char* suffix = "\n");
	static void PrintData256(const char* prefix, const string& strData, const char* suffix = "\n");
	static void PrintData256(const char* prefix, uint8_t* data, size_t size, const char* suffix = "\n");
};
