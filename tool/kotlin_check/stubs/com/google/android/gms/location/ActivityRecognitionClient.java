package com.google.android.gms.location;
import com.google.android.gms.tasks.Task; import android.app.PendingIntent;
public interface ActivityRecognitionClient { Task<Void> requestActivityUpdates(long ms, PendingIntent p); Task<Void> removeActivityUpdates(PendingIntent p);
 Task<Void> requestActivityTransitionUpdates(ActivityTransitionRequest r, PendingIntent p); Task<Void> removeActivityTransitionUpdates(PendingIntent p); }
