#pragma once
#include "common.h"

// What is known of a file from an earlier read of the app.
struct ZKnownFile
{
	enum Kind { RESOURCE = 0, MACHO = 1, OTHER_MACHO = 2 };

	uint8_t		uKind;
	int64_t		nSize;
	int64_t		nTime;			// of the last change, in nanoseconds

	string		strSHA1;		// RESOURCE: of the file
	string		strSHA256;

	// MACHO: one architecture, with a signature. Only its load commands and its
	// signature change until it is signed, so everything in between is known.
	uint32_t	uHeaderLength;	// load commands and the free space after them
	uint32_t	uCodeLength;	// where the signature starts
	bool		bGrow;			// the signature gets more room first
	string		strPages;		// SHA-256 of each page
	string		strHeaderSHA256;// of the header once the room is made
	string		strState1;		// hashing of the file, stopped just before
	string		strState256;	// the signature. Empty for the main executable.

	ZKnownFile() : uKind(RESOURCE), nSize(0), nTime(0), uHeaderLength(0), uCodeLength(0), bGrow(false) {}
};

// Hashes of the files of an app, made before it is signed: they do not depend
// on the certificate. A file counts as unchanged while its size and the time of
// its last change are the same; any other file is hashed as usual.
class ZKnownHashes
{
public:
	// Reads the app on all cores and writes what signing will need.
	static bool Make(const string& strAppFolder, const string& strFile);

	bool Load(const string& strFile, const string& strAppFolder);
	// NULL when the file is not known, or changed. Full path.
	const ZKnownFile* Find(const string& strPath) const;
	// SHA-1 and SHA-256 of a file after ZMachO::Sign: only the signature is
	// read. False when the load commands are not the expected ones.
	static bool HashSigned(const string& strPath, const ZKnownFile& known, string& strSHA1, string& strSHA256);

private:
	static bool Read(const string& strPath, bool bMachO, bool bMain, ZKnownFile& known);

	string					m_strAppFolder;
	map<string, ZKnownFile>	m_mapFiles;
};
