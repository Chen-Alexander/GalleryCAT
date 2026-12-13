package com.gallerycat

import android.app.Application

class App : Application() {
    override fun onCreate() {
        super.onCreate()
        // 进程可能由前台服务（START_STICKY）拉起，这里保证状态一定初始化
        AppState.init(this)
    }
}
