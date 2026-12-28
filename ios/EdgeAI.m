#import <React/RCTBridgeModule.h>
#import <React/RCTEventEmitter.h>
#import <React/RCTViewManager.h>

@interface RCT_EXTERN_MODULE(EdgeAI, RCTEventEmitter)

RCT_EXTERN_METHOD(generate:(NSString *)prompt
                  resolver:(RCTPromiseResolveBlock)resolve
                  rejecter:(RCTPromiseRejectBlock)reject)

RCT_EXTERN_METHOD(resolveRequest:(NSString *)requestId
                  text:(NSString *)text)

RCT_EXTERN_METHOD(rejectRequest:(NSString *)requestId
                  code:(NSString *)code
                  message:(NSString *)message)

RCT_EXTERN_METHOD(getModelConsentState:(RCTPromiseResolveBlock)resolve
                  rejecter:(RCTPromiseRejectBlock)reject)

RCT_EXTERN_METHOD(isMeteredConnection:(RCTPromiseResolveBlock)resolve
                  rejecter:(RCTPromiseRejectBlock)reject)

RCT_EXTERN_METHOD(setModelReady:(BOOL)ready)

RCT_EXTERN_METHOD(setDownloadProgress:(double)progress)

RCT_EXTERN_METHOD(setModelPhase:(NSString *)phase
                  message:(NSString *)message)

RCT_EXTERN_METHOD(excludeFromBackup:(NSString *)path)

@end

@interface RCT_EXTERN_MODULE(NativeChatViewManager, RCTViewManager)

@end
