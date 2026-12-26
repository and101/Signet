#pragma once

#include "common.h"

class ZSHA
{
public:

	// PATCH(signet): raw digests (20 and 32 bytes), via CommonCrypto on Apple platforms.
	static void SHA1Raw(const uint8_t* data, size_t size, uint8_t* hash);
	static void SHA256Raw(const uint8_t* data, size_t size, uint8_t* hash);
	static bool SHA1(uint8_t* data, size_t size, string& strOutput);
	static bool SHA1(const string& strData, string& strOutput);
	static bool SHA256(uint8_t* data, size_t size, string& strOutput);
	static bool SHA256(const string& strData, string& strOutput);
	static bool SHA(const string& strData, string& strSHA1, string& strSHA256);
	static bool SHA1Text(const string& strData, string& strOutput);
	static bool SHAFile(const char* szFile, string& strSHA1, string& strSHA256);
	static bool SHABase64(const string& strData, string& strSHA1Base64, string& strSHA256Base64);
	static bool SHABase64File(const char* szFile, string& strSHA1Base64, string& strSHA256Base64);
	static bool SHABase64FileStream(const char* szFile, string& strSHA1Base64, string& strSHA256Base64, uint32_t* pMagic = NULL,
									const std::function<bool()>& fnCancelled = nullptr);
	static void Print(const char* prefix, const uint8_t* hash, uint32_t size, const char* suffix = "\n");
	static void Print(const char* prefix, const string& strSHASum, const char* suffix = "\n");
	static void PrintData1(const char* prefix, const string& strData, const char* suffix = "\n");
	static void PrintData1(const char* prefix, uint8_t* data, size_t size, const char* suffix = "\n");
	static void PrintData256(const char* prefix, const string& strData, const char* suffix = "\n");
	static void PrintData256(const char* prefix, uint8_t* data, size_t size, const char* suffix = "\n");
};
