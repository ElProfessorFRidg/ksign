#pragma once
#include "mach-o.h"
#include "openssl.h"

struct ZKnownFile;

class ZArchO
{
public:
	ZArchO();

public:
	bool Init(uint8_t* pBase, uint32_t uLength);
	// Whether an app has this file signed as a binary, not listed as a resource.
	static bool IsSignedAsMachO(const string& strPath);

public:
	bool Sign(ZSignAsset* pSignAsset, 
				bool bForce, 
				const string& strBundleId, 
				const string& strInfoSHA1, 
				const string& strInfoSHA256, 
				const string& strCodeResourcesData);

	void PrintInfo();
	bool IsExecute();
	bool IsSigned() const;
	bool InjectDylib(bool bWeakInject, const char* szDylibFile);
	bool ChangeDylibPath(const char *oldPath, const char *newPath);
	std::vector<std::string> ListDylibs();
	void RemoveDylibs(const set<string>& setDylibs);
	// Updates the load commands for a larger signature and returns the length
	// the file must now have, or 0.
	uint32_t GrowCodeSignSpace();
	uint32_t ReallocCodeSignSpace(const string& strNewFile);

private:
	uint32_t	BO(uint32_t uVal);
	const char* GetFileType(uint32_t uFileType);
	const char* GetArch(int cpuType, int cpuSubType);
	bool		BuildCodeSignature(ZSignAsset* pSignAsset, 
									bool bForce, 
									const string& strBundleId, 
									const string& strInfoSHA1, 
									const string& strInfoSHA256,
									const string& strCodeResourcesSHA1, 
									const string& strCodeResourcesSHA256, 
									string& strOutput);

public:
	uint8_t*		m_pBase;
	uint32_t		m_uLength;
	uint32_t		m_uCodeLength;
	uint8_t*		m_pSignBase;
	uint32_t		m_uSignLength;
	string			m_strInfoPlist;
	bool			m_bEncrypted;
	bool			m_b64Bit;
	bool			m_bBigEndian;
	bool			m_bEnoughSpace;
	uint8_t*		m_pCodeSignSegment;
	uint8_t*		m_pLinkEditSegment;
	uint32_t		m_uLoadCommandsFreeSpace;
	uint32_t		m_uFileType;
	mach_header*	m_pHeader;
	uint32_t		m_uHeaderSize;
	const ZKnownFile*	m_pKnown;	// hashes made earlier, or NULL

private:
	uint64_t		m_uExecSegLimit;
};
