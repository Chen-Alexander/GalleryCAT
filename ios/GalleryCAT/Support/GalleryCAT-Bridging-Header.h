//
//  GalleryCAT-Bridging-Header.h
//  职责：把系统 CommonCrypto 头文件暴露给 Swift（PBKDF2 需要 CCKeyDerivationPBKDF）。
//
//  说明：部分 Xcode/iOS SDK 组合没有 CommonCrypto 的 Swift modulemap，此时 `import CommonCrypto`
//  无法编译。CryptoBox.swift 里用 `#if canImport(CommonCrypto)` 兼容两种环境；本桥接头始终存在，
//  因此在没有 modulemap 的环境下也能拿到 CCKeyDerivationPBKDF 等 C 函数。
//

#ifndef GALLERYCAT_BRIDGING_HEADER_H
#define GALLERYCAT_BRIDGING_HEADER_H

#import <CommonCrypto/CommonCrypto.h>

#endif /* GALLERYCAT_BRIDGING_HEADER_H */
