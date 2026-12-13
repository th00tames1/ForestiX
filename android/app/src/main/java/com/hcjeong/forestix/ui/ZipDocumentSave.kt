package com.hcjeong.forestix.ui

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal data class PreparedZip(val file:File,val suggestedName:String,val details:String?=null)

private object CreateLocalZip : ActivityResultContracts.CreateDocument("application/zip") {
    override fun createIntent(context:Context,input:String):Intent =
        super.createIntent(context,input).addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_LOCAL_ONLY,true)
}

/** Retain the completed cache file across picker cancellation or activity recreation, not the destination. */
@Stable
internal class ZipDocumentSaveState {
    private var prepared by mutableStateOf<PreparedZip?>(null)
    private var picking by mutableStateOf(false)
    private var preparing by mutableStateOf(false)
    private var copying by mutableStateOf(false)
    var notice by mutableStateOf<String?>(null)
        private set
    var error by mutableStateOf<String?>(null)
        private set

    private lateinit var scope:CoroutineScope
    private lateinit var launchPicker:(String)->Unit
    val busy:Boolean get()=preparing||picking||copying
    val activityLabel:String? get()=when {
        preparing -> "Preparing ZIP…"
        picking -> "Choose save location…"
        copying -> "Saving ZIP…"
        else -> null
    }
    val hasLastZip:Boolean get()=prepared!=null
    val details:String? get()=prepared?.details

    fun bind(scope:CoroutineScope,launch:(String)->Unit) {
        this.scope=scope
        launchPicker=launch
    }

    fun dismissError(){error=null}

    fun prepare(build:suspend ()->PreparedZip) {
        if(busy)return
        preparing=true
        notice=null
        error=null
        scope.launch {
            try { prepared=build() }
            catch(e:CancellationException){throw e}
            catch(e:Exception){error="Could not prepare ZIP. ${e.localizedMessage.orEmpty()}".trim()}
            catch(_:OutOfMemoryError){error="Not enough memory to prepare the ZIP. Your records remain on the device."}
            finally {preparing=false}
            if(error==null)saveLastZip()
        }
    }

    fun saveLastZip() {
        if(busy)return
        val zip=prepared?:return
        error=null
        notice=null
        if(!zip.file.isFile){
            prepared=null
            error="The prepared ZIP is no longer available. Prepare a new one."
            return
        }
        picking=true
        try { launchPicker(zip.suggestedName) }
        catch(e:Exception){
            picking=false
            error="Could not open the system file picker. Use Save last ZIP to retry."
        }
    }

    fun onDestination(context:Context,copyScope:CoroutineScope,destination:Uri?) {
        if(!picking)return
        picking=false
        if(destination==null){notice="Save canceled. Use Save last ZIP to try again.";return}
        val zip=prepared ?: return
        copying=true
        // Enter the cleanup-aware operation before a disappearing screen can cancel it.
        copyScope.launch(start=CoroutineStart.UNDISPATCHED) {
            try {
                val fileName=saveZipDocument(context,zip.file,destination)
                notice=if(fileName!=null)"Saved $fileName" else "ZIP saved to the selected location."
            } catch(e:CancellationException){throw e}
            catch(e:ZipDocumentSaveException){
                error=if(e.partialRemains)
                    "ZIP not saved. An incomplete file may remain at the selected location. Use Save last ZIP to retry."
                else "ZIP not saved. Use Save last ZIP to retry."
            } finally {copying=false}
        }
    }

    companion object {
        val Saver=listSaver<ZipDocumentSaveState,String>(
            save={state->listOf(state.prepared?.file?.absolutePath.orEmpty(),state.prepared?.suggestedName.orEmpty(),
                state.prepared?.details.orEmpty(),state.picking.toString(),state.notice.orEmpty())},
            restore={saved->ZipDocumentSaveState().apply {
                if(saved[0].isNotEmpty())prepared=PreparedZip(File(saved[0]),saved[1],saved[2].ifEmpty{null})
                picking=saved[3].toBoolean()
                notice=saved[4].ifEmpty{null}
            }},
        )
    }
}

@Composable
internal fun rememberZipDocumentSave():ZipDocumentSaveState {
    val state=rememberSaveable(saver=ZipDocumentSaveState.Saver){ZipDocumentSaveState()}
    val context=LocalContext.current.applicationContext
    val scope=rememberCoroutineScope()
    val picker=rememberLauncherForActivityResult(CreateLocalZip){state.onDestination(context,scope,it)}
    SideEffect {state.bind(scope){picker.launch(it)}}
    return state
}

private class ZipDocumentSaveException(val partialRemains:Boolean,cause:Throwable):IOException(cause)

private suspend fun saveZipDocument(context:Context,source:File,destination:Uri):String? {
    val resolver=context.contentResolver
    var complete=false
    try {
        return withContext(Dispatchers.IO) {
            val job=currentCoroutineContext()
            val bytes=source.length()
            if(!source.isFile||bytes<=0L)throw IOException("Prepared ZIP unavailable")
            source.inputStream().use { input ->
                resolver.openOutputStream(destination,"wt")?.use { output ->
                    copyZipBytes(input,output,bytes){job.ensureActive()}
                } ?: throw IOException("Selected location is unavailable")
            }
            complete=true // Only after the output stream has successfully closed.
            runCatching {
                resolver.query(destination,arrayOf(OpenableColumns.DISPLAY_NAME),null,null,null)?.use { cursor ->
                    if(cursor.moveToFirst())cursor.getString(0)?.takeIf(String::isNotBlank) else null
                }
            }.getOrNull()
        }
    } catch(e:Throwable) {
        if(e !is Exception && e !is OutOfMemoryError)throw e
        // ACTION_CREATE_DOCUMENT returns a *new* file, never an existing file to overwrite.
        // Remove only that incomplete output; do not touch the completed source ZIP.
        val removed=complete||withContext(NonCancellable+Dispatchers.IO){
            runCatching { DocumentsContract.deleteDocument(resolver,destination) }.getOrDefault(false)
        }
        if(e is CancellationException)throw e
        throw ZipDocumentSaveException(!removed,e)
    }
}

/** Bounded copying, with an explicit byte-count check before reporting success. */
internal fun copyZipBytes(input:InputStream,output:OutputStream,expectedBytes:Long,checkActive:()->Unit={}) {
    require(expectedBytes>0)
    var copied=0L
    val chunk=ByteArray(64*1024)
    while(true){
        checkActive()
        val count=input.read(chunk)
        if(count<0)break
        if(count>expectedBytes-copied)throw IOException("Prepared ZIP changed during save")
        output.write(chunk,0,count)
        copied+=count
    }
    checkActive()
    if(copied!=expectedBytes)throw IOException("Prepared ZIP was truncated during save")
}
