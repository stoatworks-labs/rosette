#include "Diag.h"

#include <cstdlib>
#include <ctime>
#include <fstream>
#include <mutex>

#if defined( _WIN32 )
	#include <windows.h>
#else
	#include <sys/stat.h>
#endif

namespace rosette::diag
{
namespace
{
constexpr const char* kAppName = "rosette";

std::mutex g_mutex;
std::string g_path;
bool g_wanted = false;///< init() has been called: log, once there is a line to log
bool g_ready  = false;///< the folder has been made and g_path named

std::string environmentVariable( const char* name )
{
	const char* value = std::getenv( name );
	return value ? std::string( value ) : std::string();
}

std::string homeDirectory()
{
#if defined( _WIN32 )
	std::string local = environmentVariable( "LOCALAPPDATA" );
	if( !local.empty() )
		return local;
	return environmentVariable( "USERPROFILE" );
#else
	return environmentVariable( "HOME" );
#endif
}

/// Same locations the rest of the fleet uses, so one folder holds everything.
std::string logDirectory()
{
	const std::string override_ = environmentVariable( "ROSETTE_LOG_DIR" );
	if( !override_.empty() )
		return override_;

	const std::string home = homeDirectory();
#if defined( _WIN32 )
	return home + "\\" + kAppName + "\\logs";
#elif defined( __APPLE__ )
	return home + "/Library/Logs/" + kAppName;
#else
	const std::string state = environmentVariable( "XDG_STATE_HOME" );
	return ( state.empty() ? home + "/.local/state" : state ) + "/" + kAppName + "/logs";
#endif
}

void createDirectories( const std::string& path )
{
#if defined( _WIN32 )
	std::string partial;
	for( char c : path )
	{
		partial += c;
		if( c == '\\' || c == '/' )
			CreateDirectoryA( partial.c_str(), nullptr );
	}
	CreateDirectoryA( path.c_str(), nullptr );
#else
	// mkdir(2) a component at a time, as the Windows branch does. It used to
	// be std::system( "mkdir -p '...'" ) -- a shell spawned from inside the
	// host, from the plugin's FIRST constructor, a few milliseconds of a
	// constructor that must take microseconds (`rztest --ctor`), and a quote
	// anywhere in the path ($HOME, ROSETTE_LOG_DIR) closed the shell's quote
	// early, so the folder was never made and nothing was ever logged
	// (verify.sh's "log folder" step). An existing directory is EEXIST,
	// ignored.
	std::string partial;
	for( char c : path )
	{
		if( c == '/' && !partial.empty() )
			(void)::mkdir( partial.c_str(), 0755 );
		partial += c;
	}
	(void)::mkdir( path.c_str(), 0755 );
#endif
}

std::string timestamp( const char* format )
{
	const std::time_t now = std::time( nullptr );
	std::tm local {};
#if defined( _WIN32 )
	localtime_s( &local, &now );
#else
	localtime_r( &now, &local );
#endif
	char buffer[ 64 ] {};
	std::strftime( buffer, sizeof( buffer ), format, &local );
	return buffer;
}

std::string pathIn( const std::string& directory )
{
#if defined( _WIN32 )
	return directory + "\\" + kAppName + "." + timestamp( "%Y-%m-%d" ) + ".log";
#else
	return directory + "/" + kAppName + "." + timestamp( "%Y-%m-%d" ) + ".log";
#endif
}

/// One line, appended. The caller holds g_mutex.
void append( const char* level, const std::string& message )
{
	// Opened and closed per line rather than held open. An effect logs a
	// handful of lines per session, and a plugin holding a file handle open
	// for the life of the host is a worse trade than the open() cost. It also
	// means nothing is buffered when the host exits.
	std::ofstream file( g_path, std::ios::app );
	if( !file )
		return;
	file << timestamp( "%Y-%m-%dT%H:%M:%S" ) << " " << level << " " << kAppName << ": " << message
		 << std::endl;
}

void write( const char* level, const std::string& message )
{
	std::lock_guard<std::mutex> lock( g_mutex );
	if( !g_wanted )
		return;

	// The folder is made, and the build line written, on the first line there
	// is to log -- in InitGL, in practice -- and not in init(), which runs in
	// the constructor (see Diag.h).
	if( !g_ready )
	{
		const std::string directory = logDirectory();
		createDirectories( directory );
		g_path  = pathIn( directory );
		g_ready = true;
		append( "INFO ", std::string( "plugin loaded build=" ) + __DATE__ + " " + __TIME__ );
	}

	append( level, message );
}
} // namespace

void init()
{
	std::lock_guard<std::mutex> lock( g_mutex );
	g_wanted = true;
}

void info( const std::string& message )
{
	write( "INFO ", message );
}

void warn( const std::string& message )
{
	write( "WARN ", message );
}

void error( const std::string& message )
{
	write( "ERROR", message );
}

std::string logPath()
{
	std::lock_guard<std::mutex> lock( g_mutex );
	return g_ready ? g_path : pathIn( logDirectory() );
}

} // namespace rosette::diag
