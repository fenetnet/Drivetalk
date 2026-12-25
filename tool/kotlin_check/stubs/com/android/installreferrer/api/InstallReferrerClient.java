package com.android.installreferrer.api;
public abstract class InstallReferrerClient { public static final class InstallReferrerResponse { public static final int OK=0; }
 public static Builder newBuilder(android.content.Context c){return null;} public static final class Builder { public InstallReferrerClient build(){return null;} }
 public abstract void startConnection(InstallReferrerStateListener l); public abstract void endConnection(); public abstract ReferrerDetails getInstallReferrer() throws android.os.RemoteException; }
