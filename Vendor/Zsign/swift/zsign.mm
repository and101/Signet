//
//  zsign.mm
//  feather
//
//  Created by HAHALOSAH on 5/22/24.
//

#include "zsign.hpp"
#include "common.h"
#include "openssl.h"
#include "macho.h"
#include "bundle.h"
#include "openssl.h"
#include "timer.h"
#include "archive.h"

#include <climits>
#include <ctime>
#include <memory>

#include <openssl/ocsp.h>
#include <openssl/x509.h>
#include <openssl/pem.h>
#include <openssl/bio.h>
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/asn1.h>

extern "C" {

bool CheckIfSigned(NSString *filePath) {
	ZTimer gtimer;
	@autoreleasepool {
		std::string filePathStr = [filePath UTF8String];
		
		ZMachO machO;
		bool initSuccess = machO.Init(filePathStr.c_str());
		if (!initSuccess) {
			gtimer.Print(">>> Failed to initialize ZMachO.");
			return false;
		}
		
		bool success = machO.CheckSignature();
		
		machO.Free();
		
		if (success) {
			gtimer.Print(">>> MachO is signed!");
			return true;
		} else {
			gtimer.Print(">>> MachO is not signed.");
			return false;
		}
	}
}

bool InjectDyLib(NSString *filePath, NSString *dylibPath, bool weakInject) {
	ZTimer gtimer;
	@autoreleasepool {
		std::string filePathStr = [filePath UTF8String];
		std::string dylibPathStr = [dylibPath UTF8String];
		
		ZMachO machO;
		bool initSuccess = machO.Init(filePathStr.c_str());
		if (!initSuccess) {
			gtimer.Print(">>> Failed to initialize ZMachO.");
			return false;
		}
		
		bool success = machO.InjectDylib(weakInject, dylibPathStr.c_str());
		
		machO.Free();
		
		if (success) {
			gtimer.Print(">>> Dylib injected successfully!");
			return true;
		} else {
			gtimer.Print(">>> Failed to inject dylib.");
			return false;
		}
	}
}

bool UninstallDylibs(NSString *filePath, NSArray<NSString *> *dylibPathsArray) {
	ZTimer gtimer;
	@autoreleasepool {
		std::string filePathStr = [filePath UTF8String];
		std::set<std::string> dylibsToRemove;
		
		for (NSString *dylibPath in dylibPathsArray) {
			dylibsToRemove.insert([dylibPath UTF8String]);
		}
		
		ZMachO machO;
		bool initSuccess = machO.Init(filePathStr.c_str());
		if (!initSuccess) {
			gtimer.Print(">>> Failed to initialize ZMachO.");
			return false;
		}
		
		machO.RemoveDylibs(dylibsToRemove);
		
		machO.Free();
		
		gtimer.Print(">>> Dylibs uninstalled successfully!");
		return true;
	}
}

NSArray<NSString *> *ListDylibs(NSString *filePath) {
	ZTimer gtimer;
	@autoreleasepool {
		NSMutableArray<NSString *> *dylibPathsArray = [NSMutableArray array];
		
		std::string filePathStr = [filePath UTF8String];
		
		ZMachO machO;
		bool initSuccess = machO.Init(filePathStr.c_str());
		if (!initSuccess) {
			gtimer.Print(">>> Failed to initialize ZMachO.");
			return nil;
		}
		
		std::vector<std::string> dylibPaths = machO.ListDylibs();
		
		if (!dylibPaths.empty()) {
			gtimer.Print(">>> List of dylibs in the Mach-O file:");
			for (const std::string &dylibPath : dylibPaths) {
				NSString *dylibPathStr = [NSString stringWithUTF8String:dylibPath.c_str()];
				[dylibPathsArray addObject:dylibPathStr];
			}
		} else {
			gtimer.Print(">>> No dylibs found in the Mach-O file.");
		}
		
		machO.Free();
		
		return [dylibPathsArray copy];
	}
}

bool ChangeDylibPath(NSString *filePath, NSString *oldPath, NSString *newPath) {
	ZTimer gtimer;
	@autoreleasepool {
		std::string filePathStr = [filePath UTF8String];
		std::string oldPathStr = [oldPath UTF8String];
		std::string newPathStr = [newPath UTF8String];
		
		ZMachO machO;
		bool initSuccess = machO.Init(filePathStr.c_str());
		if (!initSuccess) {
			gtimer.Print(">>> Failed to initialize ZMachO.");
			return false;
		}
		
		bool success = machO.ChangeDylibPath(oldPathStr.c_str(), newPathStr.c_str());
		
		machO.Free();
		
		if (success) {
			gtimer.Print(">>> Dylib path changed successfully!");
			return true;
		} else {
			gtimer.Print(">>> Failed to change dylib path.");
			return false;
		}
	}
}

int zsign(
	NSString *app,
	NSString *prov,
	NSString *key,
	NSString *pass,
	NSString *entitlement,
	NSString *bundleid,
	NSString *displayname,
	NSString *bundleversion,
	bool adhoc,
	bool excludeprovion,
	NSString *digestCache,
	void(^completionHandler)(BOOL success)
) {
	ZTimer atimer;
	ZTimer gtimer;
	
	bool bForce = true;
	bool bWeakInject = false;
	bool bAdhoc = adhoc;
	bool bSHA256Only = true; // PATCH(signet): SHA-256 only, as upstream now defaults to (iOS 11+)
	
	string strCertFile;
	string strPKeyFile;
	string strProvFile;
	string strPassword;
	string strBundleId;
	string strBundleVersion;
	string strDisplayName;
	string strEntitleFile;
	vector<string> arrDylibFiles;
	vector<string> arrDisDylibFiles;
	
	strPKeyFile = [key cStringUsingEncoding:NSUTF8StringEncoding];
	strProvFile = [prov cStringUsingEncoding:NSUTF8StringEncoding];
	strPassword = [pass cStringUsingEncoding:NSUTF8StringEncoding];
	strEntitleFile = [entitlement cStringUsingEncoding:NSUTF8StringEncoding];
	
	strBundleId = [bundleid cStringUsingEncoding:NSUTF8StringEncoding];
	strDisplayName = [displayname cStringUsingEncoding:NSUTF8StringEncoding];
	strBundleVersion = [bundleversion cStringUsingEncoding:NSUTF8StringEncoding];
	
	string strPath = [app cStringUsingEncoding:NSUTF8StringEncoding];
	if (!ZFile::IsFileExists(strPath.c_str())) {
		ZLog::ErrorV(">>> Invalid path! %s\n", strPath.c_str());
		return -1;
	}
	
	ZSignAsset zsa;
	if (!zsa.Init(strCertFile, strPKeyFile, strProvFile, strEntitleFile, strPassword, bAdhoc, bSHA256Only, false)) {
		return -1;
	}
	
	// PATCH(signet): signing is always forced and every result has a new path, so zsign's own cache was never read.
	bool bEnableCache = false;
	string strFolder = strPath;

	atimer.Reset();
	ZBundle bundle;
	if (digestCache.length > 0) { // PATCH(signet): reuse resource digests that still match
		bundle.SetDigestCache([digestCache fileSystemRepresentation]);
	}
	bool bRet = bundle.SignFolder(&zsa, strFolder, strBundleId, strBundleVersion, strDisplayName, arrDylibFiles, arrDisDylibFiles, bForce, bWeakInject, bEnableCache, excludeprovion);
	ZLog::PrintV(">>> Signing:\t%s %s\n", strPath.c_str(), (bAdhoc ? " (Ad-hoc)" : ""));
	atimer.PrintResult(bRet, ">>> Signed %s!", bRet ? "OK" : "Failed");
	
	if (completionHandler) { // PATCH(signet): calling a nil block segfaults
		completionHandler(bRet);
	}
	
	gtimer.Print(">>> Done.");
	return bRet ? 0 : -1;
}


int checkCert(
	NSString *prov,
	NSString *key,
	NSString *pass,
	void(^completionHandler)(int status, NSDate* expirationDate, NSString *error)
) {
	ZTimer gtimer;
	
	string strCertFile;
	string strPKeyFile;
	string strProvFile;
	string strPassword;
	string strEntitleFile;
		
	if (!key || !prov || !pass) {
		completionHandler(2, nil, @"One or more required paths or password is missing.");
		return -1;
	}
		
	strPKeyFile = [key cStringUsingEncoding:NSUTF8StringEncoding];
	strProvFile = [prov cStringUsingEncoding:NSUTF8StringEncoding];
	strPassword = [pass cStringUsingEncoding:NSUTF8StringEncoding];

	__block ZSignAsset zsa;
		
	if (!zsa.Init(strCertFile, strPKeyFile, strProvFile, strEntitleFile, strPassword, false, false, false)) {
		completionHandler(2, nil, @"Unable to initialize certificate. Please check your password.");
		return -1;
	}
		
	X509* cert = (X509*)zsa.m_x509Cert;
	if (!cert) {
		completionHandler(2, nil, @"Error loading certificate");
		return -4;
	}
	// PATCH(signet): the issuers signing accepts (the p12's own CA chain, or any embedded WWDR intermediate), not just
	// G1 and G3. `issuer` is owned here either way.
	X509 *issuer = NULL;
	STACK_OF(X509) *caCerts = (STACK_OF(X509) *)zsa.m_caCerts;
	for (int i = 0; caCerts && i < sk_X509_num(caCerts); i++) {
		X509 *candidate = sk_X509_value(caCerts, i);
		if (X509_check_issued(candidate, cert) == X509_V_OK && X509_up_ref(candidate)) {
			issuer = candidate;
			break;
		}
	}
	if (!issuer) {
		const char *issuerPEM = ZSignAsset::WWDRIntermediatePEM(X509_issuer_name_hash(cert));
		if (!issuerPEM) {
			completionHandler(2, nil, @"Unable to determine issuer of the certificate. It is signed by Apple Developer?");
			return -2;
		}
		BIO *issuerBIO = BIO_new_mem_buf(issuerPEM, (int)strlen(issuerPEM));
		issuer = issuerBIO ? PEM_read_bio_X509(issuerBIO, NULL, 0, NULL) : NULL;
		BIO_free(issuerBIO);
	}
	if (!issuer) {
		completionHandler(2, nil, @"Error loading cert or issuer");
		return -4;
	}
	
	// Extract OCSP URL from cert
	STACK_OF(ACCESS_DESCRIPTION)* aia = (STACK_OF(ACCESS_DESCRIPTION)*)X509_get_ext_d2i((X509*)cert, NID_info_access, 0, 0);
	if (!aia) {
		completionHandler(2, nil, @"No AIA (OCSP) extension found in certificate");
		return -5;
	}
	
	ASN1_IA5STRING* uri = nullptr;
	for (int i = 0; i < sk_ACCESS_DESCRIPTION_num(aia); i++) {
		ACCESS_DESCRIPTION* ad = sk_ACCESS_DESCRIPTION_value(aia, i);
		if (OBJ_obj2nid(ad->method) == NID_ad_OCSP &&
			ad->location->type == GEN_URI) {
			uri = ad->location->d.uniformResourceIdentifier;
			
			break;
		}
	}
	
	if (!uri) {
		completionHandler(2, nil, @"No OCSP URI found in certificate.");
		return -6;
	}
	
	OCSP_REQUEST* req = OCSP_REQUEST_new();
	OCSP_CERTID* cert_id = OCSP_cert_to_id(nullptr, (X509*)cert, issuer);
	OCSP_request_add0_id(req, cert_id);
	cert_id = OCSP_cert_to_id(nullptr, (X509*)cert, issuer);
	unsigned char* der = 0;
	int len = i2d_OCSP_REQUEST(req, &der);
	
	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithUTF8String:(const char *)uri->data]]];
	[request setHTTPMethod:@"POST"];
	[request setHTTPBody:[NSData dataWithBytes:der length:len]];
	[request setValue:@"application/ocsp-request" forHTTPHeaderField:@"Content-Type"];
	[request setValue:@"application/ocsp-response" forHTTPHeaderField:@"Accept"];
	
	OPENSSL_free(der);
	if (aia) {
		sk_ACCESS_DESCRIPTION_pop_free(aia, ACCESS_DESCRIPTION_free);
	}
	OCSP_REQUEST_free(req);
	X509_free(issuer);
	
	// Read the date before starting the request, so the asynchronous
	// completion does not need a borrowed certificate pointer.
	NSDate *expirationDate = nil;
	const ASN1_TIME *expirationTime = X509_get0_notAfter(cert);
	struct tm expirationComponents = {};
	if (expirationTime && ASN1_TIME_to_tm(expirationTime, &expirationComponents) == 1) {
		NSDateComponents *components = [[NSDateComponents alloc] init];
		components.year = expirationComponents.tm_year + 1900;
		components.month = expirationComponents.tm_mon + 1;
		components.day = expirationComponents.tm_mday;
		components.hour = expirationComponents.tm_hour;
		components.minute = expirationComponents.tm_min;
		components.second = expirationComponents.tm_sec;
		NSCalendar *calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
		calendar.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
		expirationDate = [calendar dateFromComponents:components];
	}

	// A copied completion block retains this ID, including on error/cancellation.
	const std::shared_ptr<OCSP_CERTID> responseCertID(cert_id, OCSP_CERTID_free);
	NSURLSession *session = [NSURLSession sharedSession];
	NSURLSessionDataTask *task = [session dataTaskWithRequest:request
		completionHandler:^(NSData * _Nullable data,
			NSURLResponse * _Nullable response,
			NSError * _Nullable error) {
		if (error) {
			completionHandler(2, nil, error.localizedDescription);
			return;
		}

		if (![response isKindOfClass:[NSHTTPURLResponse class]] ||
			[(NSHTTPURLResponse *)response statusCode] != 200 ||
			!data || data.length == 0 || data.length > LONG_MAX) {
			completionHandler(2, nil, @"Invalid response or no data");
			return;
		}

		const unsigned char *respBytes = static_cast<const unsigned char *>(data.bytes);
		const unsigned char *responseEnd = respBytes + data.length;
		// nullptr requests a new object; never pass an uninitialized output pointer.
		std::unique_ptr<OCSP_RESPONSE, decltype(&OCSP_RESPONSE_free)> resp(
			d2i_OCSP_RESPONSE(nullptr, &respBytes, static_cast<long>(data.length)),
			OCSP_RESPONSE_free);
		if (!resp || respBytes != responseEnd) {
			completionHandler(2, nil, @"Unable to decode OCSP response");
			return;
		}
		if (OCSP_response_status(resp.get()) != OCSP_RESPONSE_STATUS_SUCCESSFUL) {
			completionHandler(2, nil, @"OCSP responder returned an error");
			return;
		}

		std::unique_ptr<OCSP_BASICRESP, decltype(&OCSP_BASICRESP_free)> basic(
			OCSP_response_get1_basic(resp.get()), OCSP_BASICRESP_free);
		if (!basic || !responseCertID) {
			completionHandler(2, nil, @"Missing OCSP response details or certificate ID");
			return;
		}

		int status = V_OCSP_CERTSTATUS_UNKNOWN;
		int reason = 0;
		if (OCSP_resp_find_status(basic.get(), responseCertID.get(),
			&status, &reason, nullptr, nullptr, nullptr)) {
			completionHandler(status, expirationDate, nil);
		} else {
			completionHandler(2, expirationDate, @"Certificate not found in OCSP response");
		}
	}];

	[task resume];
	return 1;
}



}


// PATCH(signet): background digest cache for a newly imported app; see ZBundle::PrehashFolder.
uint64_t zsignPrehashTicket(void)
{
	return ZBundle::PrehashTicket();
}

bool zsignPrehash(NSString *app, NSString *digestCache, uint64_t ticket)
{
	if (app.length == 0 || digestCache.length == 0) {
		return false;
	}
	return ZBundle::PrehashFolder([app fileSystemRepresentation], [digestCache fileSystemRepresentation], ticket);
}

void zsignCancelPrehash(void)
{
	ZBundle::CancelPrehash();
}
